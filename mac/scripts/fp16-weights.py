"""Stores an ONNX model's large float32 weights as float16, each followed by a Cast back to float32.

The model still computes in float32 (same operators, same results to rounding); only the file is
half the size. Used by fetch-diarization.sh for the speaker model (embedding.onnx, 28 MB -> 15 MB).
Usage: python fp16-weights.py <in.onnx> <out.onnx>
"""
import sys

import numpy as np
import onnx
from onnx import TensorProto, helper, numpy_helper

MIN_ELEMENTS = 1024  # small tensors (biases, scales) stay float32: no size gain, keeps them exact

model = onnx.load(sys.argv[1])
graph = model.graph
casts, kept = [], []
for init in graph.initializer:
    if init.data_type != TensorProto.FLOAT or np.prod(init.dims) < MIN_ELEMENTS:
        kept.append(init)
        continue
    values = numpy_helper.to_array(init).astype(np.float16)
    assert np.isfinite(values).all(), f"{init.name} does not fit in float16"
    half = numpy_helper.from_array(values, init.name + "_fp16")
    kept.append(half)
    casts.append(helper.make_node("Cast", [half.name], [init.name], to=TensorProto.FLOAT, name=init.name + "_to_fp32"))
del graph.initializer[:]
graph.initializer.extend(kept)
nodes = casts + list(graph.node)
del graph.node[:]
graph.node.extend(nodes)
onnx.checker.check_model(model)
onnx.save(model, sys.argv[2])
print(f"{len(casts)} weights stored as float16")
