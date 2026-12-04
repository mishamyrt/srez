// Swift/MLX adaptation of GigaAM's full-context encoder.
// Copyright (c) 2026 Giga (MIT).
// Zapformer copyright 2022–2023 Xiaomi Corp. (Daniel Povey, Zengwei Yao).
// Licensed under Apache-2.0. See GigaAM-MIT.license and Zapformer-Apache-2.0.license.
@preconcurrency import MLX
@preconcurrency import MLXNN

/// Full-context, single-utterance encoder for the official GigaAM-v4 RNN-T checkpoint.
struct GigaAMZapformerEncoder {
    private let frontend: Frontend
    private let stacks: [EncoderStack]
    private let cosines: MLXArray
    private let sines: MLXArray
    private let outputScale: MLXArray
    private let outputEpsilon: MLXArray

    init(store: GigaAMTensorStore) throws {
        frontend = try Frontend(store: store)
        let prefix = "model.encoder.encoder"
        stacks = try [
            EncoderStack(
                store: store,
                prefix: "\(prefix).encoders.0",
                layers: 4,
                heads: 12,
                kernel: 5,
                factor: 1
            ),
            EncoderStack(
                store: store,
                prefix: "\(prefix).encoders.1",
                layers: 11,
                heads: 16,
                kernel: 0,
                factor: 2
            ),
            EncoderStack(
                store: store,
                prefix: "\(prefix).encoders.2",
                layers: 4,
                heads: 12,
                kernel: 5,
                factor: 1
            ),
        ]
        let rotaryPrefix = "\(prefix).rope_bank.tables.ed32_S10000_b10000"
        cosines = try store.load("\(rotaryPrefix).cos").asType(.float32)
        sines = try store.load("\(rotaryPrefix).sin").asType(.float32)
        outputScale = try store.load("\(prefix).out_norm.scale").asType(.float32)
        outputEpsilon = try store.load("\(prefix).out_norm.eps").asType(.float32)
    }

    func forward(features: MLXArray, length: Int) throws -> GigaAMEncoderOutput {
        let frames = (length + 3) / 4
        guard frames <= cosines.dim(2) else {
            throw GigaAMError
                .invalidArguments("Audio exceeds GigaAM v4 rotary position table")
        }

        // A single utterance can be trimmed before the frontend, so neither the
        // full-context attention nor the convolution mean needs a padding mask.
        var encoded = frontend.forward(features[0..., 0..., 0 ..< length])
        for stack in stacks {
            try Task.checkCancellation()
            encoded = stack.forward(encoded, cosines: cosines, sines: sines)
        }
        let rms =
            sqrt(mean(square(encoded), axis: -1, keepDims: true) + square(outputEpsilon))
        encoded = transposed(encoded * (outputScale / rms), 0, 2, 1)
        eval(encoded)
        return GigaAMEncoderOutput(encoded: encoded, length: frames)
    }

    private struct Frontend {
        private let convolutions: [Convolution2D]
        private let depthwise: Convolution2D
        private let pointwiseIn: Convolution2D
        private let pointwiseOut: Convolution2D
        private let projection: GigaAMLinear

        init(store: GigaAMTensorStore) throws {
            let prefix = "model.encoder.encoder_embed"
            convolutions = try (1 ... 3).map { try Convolution2D(
                store,
                "\(prefix).conv\($0)"
            ) }
            depthwise = try Convolution2D(store, "\(prefix).convnext.depthwise_conv")
            pointwiseIn = try Convolution2D(store, "\(prefix).convnext.pointwise_conv1")
            pointwiseOut = try Convolution2D(store, "\(prefix).convnext.pointwise_conv2")
            projection = try linear(store, "\(prefix).out")
        }

        func forward(_ features: MLXArray) -> MLXArray {
            let input = expandedDimensions(transposed(features, 0, 2, 1), axis: -1)
            var x = silu(convolutions[0].forward(Self.padCausally(input)))
            for convolution in convolutions.dropFirst() {
                x = silu(convolution.forward(x, stride: 2, padding: [1, 0]))
            }
            let residual = depthwise.forward(Self.padCausally(x), groups: 64)
            x += pointwiseOut.forward(silu(pointwiseIn.forward(residual)))
            // PyTorch flattens channels before frequency.
            return projection.forward(transposed(x, 0, 1, 3, 2).reshaped([
                1,
                x.dim(1),
                -1,
            ]))
        }

        private static func padCausally(_ x: MLXArray) -> MLXArray {
            padded(x, widths: [0, [2, 0], 1, 0])
        }
    }

    private struct Convolution2D {
        private let weight: MLXArray
        private let bias: MLXArray

        init(_ store: GigaAMTensorStore, _ prefix: String) throws {
            weight = try transposed(store.load("\(prefix).weight"), 0, 2, 3, 1)
            bias = try store.load("\(prefix).bias")
        }

        func forward(
            _ x: MLXArray,
            stride: Int = 1,
            padding: IntOrPair = 0,
            groups: Int = 1
        ) -> MLXArray {
            conv2d(x, weight, stride: .init(stride), padding: padding, groups: groups) +
                bias
        }
    }

    private struct EncoderStack {
        private let factor: Int
        private let projection: MLXArray
        private let inputScale: MLXArray
        private let residualScales: MLXArray
        private let layers: [EncoderLayer]

        init(
            store: GigaAMTensorStore,
            prefix: String,
            layers: Int,
            heads: Int,
            kernel: Int,
            factor: Int
        ) throws {
            self.factor = factor
            let weight = try store.load("\(prefix).proj.weight").asType(.float32)
            projection = weight * (1 / (Float(weight.dim(1)).squareRoot() * 0.3))
            inputScale = try store.load("\(prefix).input_scale")
            residualScales = try store.load("\(prefix).residual_scales")
            self.layers = try (0 ..< layers).map {
                try EncoderLayer(
                    store: store,
                    prefix: "\(prefix).layers.\($0)",
                    heads: heads,
                    kernel: kernel
                )
            }
        }

        func forward(_ input: MLXArray, cosines: MLXArray, sines: MLXArray) -> MLXArray {
            let frames = input.dim(1)
            let channels = input.dim(2)
            let extraFrames = (factor - frames % factor) % factor
            let grouped = padded(input, widths: [0, [0, extraFrames], 0])
                .reshaped([1, -1, channels * factor])
            let positions = grouped.dim(1)
            let cosines = cosines[0..., 0..., 0 ..< positions, 0...]
            let sines = sines[0..., 0..., 0 ..< positions, 0...]

            var x = matmul(grouped, transposed(projection))
            var bypass = residualScales[0] * x
            x = inputScale * x
            for (index, layer) in layers.enumerated() {
                x = layer.forward(x, cosines: cosines, sines: sines)
                bypass += residualScales[index + 1] * x
                eval(x, bypass)
            }

            let result = (grouped + matmul(bypass, projection)).reshaped([
                1,
                -1,
                channels,
            ])
            return result[0..., 0 ..< frames, 0...]
        }
    }

    private struct EncoderLayer {
        private let feedForward: FeedForward
        private let attention: Attention
        private let convolution: Convolution?
        private let secondFeedForward: FeedForward?
        private let normWeight: MLXArray

        init(store: GigaAMTensorStore, prefix: String, heads: Int, kernel: Int) throws {
            feedForward = try FeedForward(store, "\(prefix).feed_forward1")
            attention = try Attention(store, "\(prefix).self_attn", heads: heads)
            convolution = kernel > 0 ? try Convolution(
                store,
                "\(prefix).conv_module",
                kernel: kernel
            ) : nil
            secondFeedForward = kernel > 0 ? try FeedForward(
                store,
                "\(prefix).feed_forward2"
            ) : nil
            normWeight = try store.load("\(prefix).norm.weight").asType(.float32)
        }

        func forward(_ input: MLXArray, cosines: MLXArray, sines: MLXArray) -> MLXArray {
            var x = input + feedForward.forward(input)
            x += attention.forward(
                queryKey: input,
                valueGate: x,
                cosines: cosines,
                sines: sines
            )
            if let convolution, let secondFeedForward {
                x += convolution.forward(x)
                x += secondFeedForward.forward(x)
            }
            return MLXFast.rmsNorm(
                input + 0.25 * (x - input),
                weight: normWeight,
                eps: 1e-6
            )
        }
    }

    private struct FeedForward {
        private let projectionIn: GigaAMLinear
        private let projectionOut: GigaAMLinear

        init(_ store: GigaAMTensorStore, _ prefix: String) throws {
            projectionIn = try linear(store, "\(prefix).in_proj")
            projectionOut = try linear(store, "\(prefix).out_proj")
        }

        func forward(_ x: MLXArray) -> MLXArray {
            projectionOut.forward(silu(projectionIn.forward(x)))
        }
    }

    private struct Attention {
        private let heads: Int
        private let normWeight: MLXArray
        private let queryKeyProjection: GigaAMLinear
        private let valueGateProjection: GigaAMLinear
        private let projectionOut: GigaAMLinear

        init(_ store: GigaAMTensorStore, _ prefix: String, heads: Int) throws {
            self.heads = heads
            normWeight = try store.load("\(prefix).in_norm.weight").asType(.float32)
            queryKeyProjection = try linear(store, "\(prefix).qk_in_proj")
            valueGateProjection = try linear(store, "\(prefix).vg_in_proj")
            projectionOut = try linear(store, "\(prefix).out_proj")
        }

        func forward(
            queryKey: MLXArray,
            valueGate: MLXArray,
            cosines: MLXArray,
            sines: MLXArray
        ) -> MLXArray {
            let normalized = MLXFast.rmsNorm(queryKey, weight: normWeight, eps: 1e-6)
            let (query, key) = queryKeyProjection.forward(normalized).split(axis: -1)
            let gates = valueGateProjection.forward(valueGate).split(parts: 3, axis: -1)
            let attended = MLXFast.scaledDotProductAttention(
                queries: rotate(splitHeads(query), cosines: cosines, sines: sines),
                keys: rotate(splitHeads(key), cosines: cosines, sines: sines),
                values: splitHeads(gates[0] * sigmoid(gates[1])),
                scale: 1 / Float(32).squareRoot(),
                mask: .none
            )
            let merged = transposed(attended, 0, 2, 1, 3).reshaped(gates[0].shape)
            return projectionOut.forward(merged * sigmoid(gates[2]))
        }

        private func splitHeads(_ x: MLXArray) -> MLXArray {
            transposed(x.reshaped([1, -1, heads, 32]), 0, 2, 1, 3)
        }

        private func rotate(
            _ x: MLXArray,
            cosines: MLXArray,
            sines: MLXArray
        ) -> MLXArray {
            let pairs = x.reshaped([1, heads, x.dim(2), 16, 2])
            let even = pairs[0..., 0..., 0..., 0..., 0]
            let odd = pairs[0..., 0..., 0..., 0..., 1]
            return stacked(
                [even * cosines - odd * sines, even * sines + odd * cosines],
                axis: -1
            )
            .reshaped(x.shape)
        }
    }

    private struct Convolution {
        private let padding: Int
        private let projectionIn: GigaAMLinear
        private let depthwiseWeight: MLXArray
        private let depthwiseBias: MLXArray
        private let meanWeight: MLXArray
        private let projectionOut: GigaAMLinear

        init(_ store: GigaAMTensorStore, _ prefix: String, kernel: Int) throws {
            padding = kernel / 2
            projectionIn = try linear(store, "\(prefix).in_proj")
            depthwiseWeight = try transposed(
                store.load("\(prefix).depthwise_conv.weight"),
                0,
                2,
                1
            )
            depthwiseBias = try store.load("\(prefix).depthwise_conv.bias")
            meanWeight = try store.load("\(prefix).weighted_mean.weights")
            projectionOut = try linear(store, "\(prefix).out_proj")
        }

        func forward(_ x: MLXArray) -> MLXArray {
            let (signal, gate) = projectionIn.forward(x).split(axis: -1)
            let local = conv1d(
                signal,
                depthwiseWeight,
                padding: padding,
                groups: signal.dim(2)
            ) + depthwiseBias
            let global = mean(signal, axis: 1, keepDims: true) * meanWeight
            return projectionOut.forward(silu((local + global) * sigmoid(gate)))
        }
    }

    private static func linear(
        _ store: GigaAMTensorStore,
        _ prefix: String
    ) throws -> GigaAMLinear {
        try GigaAMLinear(
            store: store,
            weightName: "\(prefix).weight",
            biasName: "\(prefix).bias"
        )
    }
}
