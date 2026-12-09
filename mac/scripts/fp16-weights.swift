#!/usr/bin/env swift
// Stores an ONNX model's large float32 weights as float16, each followed by a Cast back to float32.
//
// The model still computes in float32 (same operators, same results to rounding); only the stored
// file is half the size. Used by fetch-diarization.sh for embedding.onnx (28 -> 15 MB) with zero
// external dependencies (Swift stdlib Float16 only; no Python or uv).
// Usage: swift scripts/fp16-weights.swift <in.onnx> <out.onnx>

import Foundation

let minElements = 1024 // small tensors (biases, scales) stay float32: no size gain, keeps them exact
let tensorFloat: UInt64 = 1
let tensorFloat16: UInt64 = 10
let attrInt: UInt64 = 2

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("fp16-weights.swift: \(message)\n".utf8))
    exit(1)
}

// MARK: - Minimal Protobuf wire codec (proto3 binary format)

struct Field {
    let number: UInt64
    let wireType: UInt8
    let raw: Data // complete encoded field bytes (tag + payload), preserved untouched unless rewritten
    let payload: Data // payload bytes (for wireType 2) or varint/fixed bytes
    let varint: UInt64
}

func readVarint(_ data: Data, at offset: inout Int) -> UInt64 {
    var result: UInt64 = 0
    var shift: UInt64 = 0
    while offset < data.endIndex {
        let byte = data[offset]
        offset += 1
        if shift >= 64 { fail("varint overflow") }
        result |= UInt64(byte & 0x7F) << shift
        if (byte & 0x80) == 0 { return result }
        shift += 7
    }
    fail("truncated varint")
}

func encodeVarint(_ value: UInt64) -> Data {
    var v = value
    var out = Data()
    while v >= 0x80 {
        out.append(UInt8((v & 0x7F) | 0x80))
        v >>= 7
    }
    out.append(UInt8(v))
    return out
}

func encodeTag(field: UInt64, wireType: UInt8) -> Data {
    encodeVarint((field << 3) | UInt64(wireType))
}

func encodeBytes(field: UInt64, _ bytes: Data) -> Data {
    var out = encodeTag(field: field, wireType: 2)
    out.append(encodeVarint(UInt64(bytes.count)))
    out.append(bytes)
    return out
}

func encodeString(field: UInt64, _ string: String) -> Data {
    encodeBytes(field: field, Data(string.utf8))
}

func encodeVarintField(field: UInt64, _ value: UInt64) -> Data {
    var out = encodeTag(field: field, wireType: 0)
    out.append(encodeVarint(value))
    return out
}

func parseFields(_ data: Data) -> [Field] {
    var fields: [Field] = []
    var i = data.startIndex
    while i < data.endIndex {
        let start = i
        let tag = readVarint(data, at: &i)
        let number = tag >> 3
        let wireType = UInt8(tag & 0x07)
        switch wireType {
        case 0:
            let v = readVarint(data, at: &i)
            fields.append(Field(number: number, wireType: 0, raw: data[start..<i], payload: Data(), varint: v))
        case 1:
            guard i + 8 <= data.endIndex else { fail("truncated 64-bit field") }
            let p = data[i..<(i + 8)]
            i += 8
            fields.append(Field(number: number, wireType: 1, raw: data[start..<i], payload: p, varint: 0))
        case 2:
            let len = Int(readVarint(data, at: &i))
            guard len >= 0, i + len <= data.endIndex else { fail("truncated length-delimited field") }
            let p = data[i..<(i + len)]
            i += len
            fields.append(Field(number: number, wireType: 2, raw: data[start..<i], payload: p, varint: 0))
        case 5:
            guard i + 4 <= data.endIndex else { fail("truncated 32-bit field") }
            let p = data[i..<(i + 4)]
            i += 4
            fields.append(Field(number: number, wireType: 5, raw: data[start..<i], payload: p, varint: 0))
        default:
            fail("unsupported protobuf wire type \(wireType)")
        }
    }
    return fields
}

// MARK: - ONNX TensorProto & Cast NodeProto transform

func makeCastNode(from inputName: String, to outputName: String) -> Data {
    var attr = Data()
    attr.append(encodeString(field: 1, "to"))
    attr.append(encodeVarintField(field: 3, tensorFloat))
    attr.append(encodeVarintField(field: 20, attrInt))

    var node = Data()
    node.append(encodeString(field: 1, inputName))
    node.append(encodeString(field: 2, outputName))
    node.append(encodeString(field: 3, outputName + "_to_fp32"))
    node.append(encodeString(field: 4, "Cast"))
    node.append(encodeBytes(field: 5, attr))
    return node
}

func convertFloat32BytesToFloat16(_ bytes: Data, name: String) -> Data {
    guard bytes.count % 4 == 0 else { fail("\(name): raw_data byte count \(bytes.count) not a multiple of 4") }
    let count = bytes.count / 4
    var out = Data(count: count * 2)
    bytes.withUnsafeBytes { src in
        out.withUnsafeMutableBytes { dst in
            let inPtr = src.bindMemory(to: UInt32.self)
            let outPtr = dst.bindMemory(to: UInt16.self)
            for idx in 0..<count {
                let f32 = Float(bitPattern: UInt32(littleEndian: inPtr[idx]))
                let f16 = Float16(f32)
                if !f16.isFinite { fail("\(name) does not fit in float16 (value \(f32) at index \(idx))") }
                outPtr[idx] = f16.bitPattern.littleEndian
            }
        }
    }
    return out
}

/// Converts a large internal float32 TensorProto initializer to float16; returns nil if left as-is.
func convertInitializer(_ tensorBytes: Data) -> (tensor: Data, castNode: Data)? {
    let fields = parseFields(tensorBytes)
    var dims: [Int] = []
    var dataType: UInt64 = 0
    var name: String?
    var rawData: Data?
    var floatData = Data()
    var hasExternalOrSegment = false

    for f in fields {
        switch (f.number, f.wireType) {
        case (1, 0):
            dims.append(Int(Int64(bitPattern: f.varint)))
        case (1, 2):
            var p = f.payload.startIndex
            while p < f.payload.endIndex {
                dims.append(Int(Int64(bitPattern: readVarint(f.payload, at: &p))))
            }
        case (2, 0):
            dataType = f.varint
        case (3, _):
            hasExternalOrSegment = true
        case (4, 2), (4, 5):
            floatData.append(f.payload)
        case (8, 2):
            name = String(data: f.payload, encoding: .utf8)
        case (9, 2):
            rawData = f.payload
        case (14, 0):
            if f.varint != 0 { hasExternalOrSegment = true }
        default:
            break
        }
    }

    guard dataType == tensorFloat, !hasExternalOrSegment, let origName = name, !origName.isEmpty else { return nil }
    let elementCount = dims.isEmpty ? 0 : dims.reduce(1, *)
    guard elementCount >= minElements else { return nil }

    let sourceBytes: Data
    if let raw = rawData, !raw.isEmpty {
        sourceBytes = raw
    } else if !floatData.isEmpty {
        sourceBytes = floatData
    } else {
        return nil
    }
    guard sourceBytes.count == elementCount * 4 else {
        fail("\(origName): expected \(elementCount * 4) float32 bytes, got \(sourceBytes.count)")
    }

    let fp16Name = origName + "_fp16"
    let fp16Bytes = convertFloat32BytesToFloat16(sourceBytes, name: origName)

    var newTensor = Data()
    for f in fields {
        switch f.number {
        case 2, 4, 8, 9: continue // replaced below
        default: newTensor.append(f.raw)
        }
    }
    newTensor.append(encodeVarintField(field: 2, tensorFloat16))
    newTensor.append(encodeString(field: 8, fp16Name))
    newTensor.append(encodeBytes(field: 9, fp16Bytes))
    return (newTensor, makeCastNode(from: fp16Name, to: origName))
}

func convertGraph(_ graphBytes: Data) -> (graph: Data, convertedCount: Int) {
    let fields = parseFields(graphBytes)
    var castNodes: [Data] = []
    var converted = 0

    // Rewrite initializers first so we know every Cast node to prepend before existing graph nodes.
    var rewritten: [(number: UInt64, raw: Data)] = []
    rewritten.reserveCapacity(fields.count)
    for f in fields {
        if f.number == 5, f.wireType == 2, let (tensor, cast) = convertInitializer(f.payload) {
            rewritten.append((5, encodeBytes(field: 5, tensor)))
            castNodes.append(encodeBytes(field: 1, cast))
            converted += 1
        } else {
            rewritten.append((f.number, f.raw))
        }
    }

    var out = Data()
    out.reserveCapacity(graphBytes.count / 2 + 65536)
    var insertedCasts = false
    for item in rewritten {
        if !insertedCasts, item.number == 1 {
            for c in castNodes { out.append(c) }
            insertedCasts = true
        }
        out.append(item.raw)
    }
    if !insertedCasts {
        for c in castNodes { out.append(c) }
    }
    return (out, converted)
}

// MARK: - Main

guard CommandLine.arguments.count == 3 else {
    fail("usage: swift scripts/fp16-weights.swift <in.onnx> <out.onnx>")
}
let inputURL = URL(fileURLWithPath: CommandLine.arguments[1])
let outputURL = URL(fileURLWithPath: CommandLine.arguments[2])

guard let modelData = try? Data(contentsOf: inputURL) else {
    fail("could not read \(inputURL.path)")
}

let topFields = parseFields(modelData)
var outModel = Data()
outModel.reserveCapacity(modelData.count / 2 + 65536)
var graphCount = 0
var totalConverted = 0

for f in topFields {
    if f.number == 7, f.wireType == 2 {
        let (newGraph, count) = convertGraph(f.payload)
        outModel.append(encodeBytes(field: 7, newGraph))
        graphCount += 1
        totalConverted += count
    } else {
        outModel.append(f.raw)
    }
}

guard graphCount == 1, totalConverted > 0 else {
    fail("unexpected ONNX model (graphs=\(graphCount), converted=\(totalConverted))")
}

do {
    try outModel.write(to: outputURL, options: .atomic)
} catch {
    fail("could not write \(outputURL.path): \(error.localizedDescription)")
}
print("\(totalConverted) weights stored as float16")
