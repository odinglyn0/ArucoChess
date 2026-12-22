import hashlib
from pathlib import Path
import sys

import coremltools as ct
import numpy as np
import onnx
import torch
from torch.nn import functional as f


class Occupancy(torch.nn.Module):
    def __init__(self, graph):
        super().__init__()
        self.graph = graph
        self.params = {}
        for i, value in enumerate(graph.initializer):
            self.register_buffer(f"w{i}", torch.from_numpy(onnx.numpy_helper.to_array(value).copy()))
            self.params[value.name] = f"w{i}"

    def forward(self, tiles):
        values = {key: getattr(self, name) for key, name in self.params.items()}
        values["input"] = tiles
        for node in self.graph.node:
            a = {x.name: onnx.helper.get_attribute_value(x) for x in node.attribute}
            args = [values[key] for key in node.input]
            x = args[0]
            match node.op_type:
                case "Conv":
                    y = f.conv2d(*args, stride=a["strides"], padding=a["pads"][:2],
                                 dilation=a["dilations"], groups=a["group"])
                case "HardSigmoid":
                    y = f.hardsigmoid(x)
                case "Mul":
                    y = x * args[1]
                case "Add":
                    y = x + args[1]
                case "GlobalAveragePool":
                    y = f.adaptive_avg_pool2d(x, 1)
                case "Relu":
                    y = f.relu(x)
                case "Flatten":
                    y = x.flatten(1)
                case "Gemm":
                    y = f.linear(*args)
                case _:
                    raise ValueError(node.op_type)
            values[node.output[0]] = y
        return values[self.graph.output[0].name]


source = Path(sys.argv[1])
if hashlib.sha256(source.read_bytes()).hexdigest() != "dcafa86708036f1c50d2471bcfef838a3973e63bc6e3eef08dd3adccf6e0067d":
    raise ValueError("Unexpected occupancy weights")
shape = (8, 3, 100, 100)
model = Occupancy(onnx.load(source).graph).eval()
traced = torch.jit.trace(model, torch.zeros(shape), check_trace=False)
converted = ct.convert(
    traced, inputs=[ct.TensorType(name="tiles", shape=shape, dtype=np.float32)],
    outputs=[ct.TensorType(name="logits", dtype=np.float32)],
    minimum_deployment_target=ct.target.iOS16, convert_to="mlprogram",
)
converted.author = "CrispStrobe"
converted.license = "MIT"
converted.save("Models/Occupancy.mlpackage")
