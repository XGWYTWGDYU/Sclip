import COnnxRuntime
import Foundation

/// A thin Swift wrapper over the ONNX Runtime C API: one environment, sessions that take and return float tensors.
final class OnnxRuntime: @unchecked Sendable {
    static let shared = try? OnnxRuntime()

    let api: UnsafePointer<OrtApi>
    private let env: OpaquePointer
    let memory: OpaquePointer

    private init() throws {
        guard let base = OrtGetApiBase(), let api = base.pointee.GetApi(UInt32(ORT_API_VERSION)) else {
            throw AppError.message("无法加载 ONNX Runtime。")
        }
        self.api = api
        var env: OpaquePointer?
        try Self.check(api, api.pointee.CreateEnv(ORT_LOGGING_LEVEL_ERROR, "sclip", &env))
        guard let env else { throw AppError.message("无法创建 ONNX Runtime 环境。") }
        self.env = env
        var memory: OpaquePointer?
        try Self.check(api, api.pointee.CreateCpuMemoryInfo(OrtDeviceAllocator, OrtMemTypeDefault, &memory))
        guard let memory else { throw AppError.message("无法创建 ONNX Runtime 内存描述。") }
        self.memory = memory
    }

    static func check(_ api: UnsafePointer<OrtApi>, _ status: OpaquePointer?) throws {
        guard let status else { return }
        let message = api.pointee.GetErrorMessage(status).map { String(cString: $0) } ?? "未知错误"
        api.pointee.ReleaseStatus(status)
        throw AppError.message("ONNX Runtime：\(message)")
    }
    func check(_ status: OpaquePointer?) throws { try Self.check(api, status) }

    /// Loads a model. `threads` is the number of cores one run may use.
    /// `coreML`: Core ML execution-provider options (e.g. MLComputeUnits); nil runs on the CPU only.
    /// `fixed` pins named free dimensions of the model's input (static shapes let Core ML compile the whole graph).
    func session(_ url: URL, threads: Int, coreML: [String: String]? = nil, fixed: [String: Int64] = [:]) throws -> Session {
        var options: OpaquePointer?
        try check(api.pointee.CreateSessionOptions(&options))
        defer { api.pointee.ReleaseSessionOptions(options) }
        try check(api.pointee.SetIntraOpNumThreads(options, Int32(threads)))
        try check(api.pointee.SetSessionGraphOptimizationLevel(options, ORT_ENABLE_ALL))
        // Prevent ONNX Runtime's CPU BFCArena from holding onto peak activation chunks (128 MB+) forever.
        try check(api.pointee.DisableCpuMemArena(options))
        if fixed.isEmpty {
            try check(api.pointee.DisableMemPattern(options))
        }
        for (name, value) in fixed {
            try check(api.pointee.AddFreeDimensionOverrideByName(options, name, value))
        }
        if let coreML {
            let keys = coreML.keys.sorted()
            let cKeys = keys.map { strdup($0) }, cValues = keys.map { strdup(coreML[$0]!) }
            defer { (cKeys + cValues).forEach { free($0) } }
            var keyPointers = cKeys.map { UnsafePointer<CChar>($0) }, valuePointers = cValues.map { UnsafePointer<CChar>($0) }
            try check(api.pointee.SessionOptionsAppendExecutionProvider(options, "CoreML", &keyPointers, &valuePointers, keys.count))
        }
        var session: OpaquePointer?
        try url.path.withCString { path in try check(api.pointee.CreateSession(env, path, options, &session)) }
        guard let session else { throw AppError.message("无法载入模型 \(url.lastPathComponent)。") }
        return try Session(runtime: self, session: session)
    }

    /// A loaded model with one float input and one float output. Runs may happen on several threads at once.
    final class Session: @unchecked Sendable {
        private let runtime: OnnxRuntime
        private let session: OpaquePointer
        private let inputName: String
        private let outputName: String

        fileprivate init(runtime: OnnxRuntime, session: OpaquePointer) throws {
            self.runtime = runtime
            self.session = session
            let api = runtime.api
            var allocator: UnsafeMutablePointer<OrtAllocator>?
            try runtime.check(api.pointee.GetAllocatorWithDefaultOptions(&allocator))
            func name(_ get: (UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>) -> OpaquePointer?) throws -> String {
                var raw: UnsafeMutablePointer<CChar>?
                try runtime.check(get(&raw))
                guard let raw else { return "" }
                defer { _ = api.pointee.AllocatorFree(allocator, raw) }
                return String(cString: raw)
            }
            inputName = try name { api.pointee.SessionGetInputName(session, 0, allocator, $0) }
            outputName = try name { api.pointee.SessionGetOutputName(session, 0, allocator, $0) }
        }

        deinit { runtime.api.pointee.ReleaseSession(session) }

        /// Runs the model on `input` (shape `shape`) and returns the output values and shape.
        func run(_ input: inout [Float], shape: [Int64]) throws -> (values: [Float], shape: [Int]) {
            let api = runtime.api
            var value: OpaquePointer?
            try input.withUnsafeMutableBytes { bytes in
                try shape.withUnsafeBufferPointer { dims in
                    try runtime.check(api.pointee.CreateTensorWithDataAsOrtValue(
                        runtime.memory, bytes.baseAddress, bytes.count, dims.baseAddress, dims.count,
                        ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT, &value))
                }
            }
            defer { api.pointee.ReleaseValue(value) }
            var output: OpaquePointer?
            try inputName.withCString { inputName in
                try outputName.withCString { outputName in
                    var inputNames: [UnsafePointer<CChar>?] = [inputName]
                    var outputNames: [UnsafePointer<CChar>?] = [outputName]
                    var inputs: [OpaquePointer?] = [value]
                    var outputs: [OpaquePointer?] = [nil]
                    try runtime.check(api.pointee.Run(session, nil, &inputNames, &inputs, 1, &outputNames, 1, &outputs))
                    output = outputs[0]
                }
            }
            defer { api.pointee.ReleaseValue(output) }
            var info: OpaquePointer?
            try runtime.check(api.pointee.GetTensorTypeAndShape(output, &info))
            defer { api.pointee.ReleaseTensorTypeAndShapeInfo(info) }
            var count = 0
            try runtime.check(api.pointee.GetDimensionsCount(info, &count))
            var dims = [Int64](repeating: 0, count: count)
            try runtime.check(api.pointee.GetDimensions(info, &dims, count))
            var data: UnsafeMutableRawPointer?
            try runtime.check(api.pointee.GetTensorMutableData(output, &data))
            let total = dims.reduce(1) { $0 * Int($1) }
            guard let data else { return ([], dims.map(Int.init)) }
            let values = Array(UnsafeBufferPointer(start: data.assumingMemoryBound(to: Float.self), count: total))
            return (values, dims.map(Int.init))
        }
    }
}
