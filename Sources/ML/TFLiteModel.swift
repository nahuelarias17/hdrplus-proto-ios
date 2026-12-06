import Foundation
import TensorFlowLite

/// Envoltorio mínimo de un intérprete TFLite: intenta el delegado Metal (GPU) y,
/// si el modelo tiene una operación que la GPU no soporta, cae a CPU.
final class TFLiteModel {
    private let interpreter: Interpreter
    let usesGPU: Bool

    init(url: URL) throws {
        var options = Interpreter.Options()
        options.threadCount = 4
        if let gpu = try? Interpreter(modelPath: url.path, options: options, delegates: [MetalDelegate()]),
           (try? gpu.allocateTensors()) != nil {
            interpreter = gpu
            usesGPU = true
        } else {
            interpreter = try Interpreter(modelPath: url.path, options: options)
            try interpreter.allocateTensors()
            usesGPU = false
        }
    }

    var inputCount: Int { interpreter.inputTensorCount }

    func inputShape(_ i: Int) throws -> [Int] {
        try interpreter.input(at: i).shape.dimensions
    }

    func outputShape(_ i: Int) throws -> [Int] {
        try interpreter.output(at: i).shape.dimensions
    }

    /// Corre el modelo con entradas float32 (NHWC) y devuelve la salida 0.
    func run(_ inputs: [[Float]]) throws -> [Float] {
        for (i, values) in inputs.enumerated() {
            let data = values.withUnsafeBufferPointer { Data(buffer: $0) }
            try interpreter.copy(data, toInputAt: i)
        }
        try interpreter.invoke()
        let out = try interpreter.output(at: 0)
        return out.data.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
    }
}
