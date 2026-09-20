import Foundation

enum EngineMethod: String, Codable, Sendable {
    case setupStatus
    case templates
    case scan
    case process
    case batchStart
    case batchResume
    case batchRetry
    case cancel
}

protocol EngineClient: Sendable {
    func setupStatus(id: UUID) -> AsyncThrowingStream<EngineEvent, Error>
    func templates(id: UUID) -> AsyncThrowingStream<EngineEvent, Error>
    func scan(_ request: ScanRequest, id: UUID) -> AsyncThrowingStream<EngineEvent, Error>
    func process(_ request: ProcessRequest, id: UUID) -> AsyncThrowingStream<EngineEvent, Error>
    func batchStart(_ request: BatchStartRequest, id: UUID) -> AsyncThrowingStream<EngineEvent, Error>
    func batchResume(_ request: BatchResumeRequest, id: UUID) -> AsyncThrowingStream<EngineEvent, Error>
    func batchRetry(_ request: BatchRetryRequest, id: UUID) -> AsyncThrowingStream<EngineEvent, Error>
    func cancel(_ requestID: UUID)
}

enum EngineClientError: LocalizedError, Equatable {
    case unavailable(String)
    case malformedResponse(String)
    case processFailed(String)

    var errorDescription: String? {
        switch self {
        case let .unavailable(message), let .malformedResponse(message), let .processFailed(message):
            message
        }
    }
}

enum EngineWire {
    static let version = "1"
}

/// The wire envelope has a method-specific `params` object while retaining a
/// single strongly typed Swift representation.
struct EngineWireRequest: Codable, Equatable, Sendable {
    let version: String
    let id: UUID
    let method: EngineMethod
    private let payload: Payload

    private enum Payload: Equatable, Sendable {
        case setupStatus(SetupStatusRequest)
        case scan(ScanRequest)
        case process(ProcessRequest)
        case batchStart(BatchStartRequest)
        case batchResume(BatchResumeRequest)
        case batchRetry(BatchRetryRequest)
        case cancel(CancelRequest)
    }

    init(id: UUID = UUID(), method: EngineMethod, params: SetupStatusRequest) {
        precondition(method == .setupStatus || method == .templates)
        version = EngineWire.version
        self.id = id
        self.method = method
        payload = .setupStatus(params)
    }

    init(id: UUID = UUID(), method: EngineMethod, params: ScanRequest) {
        precondition(method == .scan)
        version = EngineWire.version
        self.id = id
        self.method = method
        payload = .scan(params)
    }

    init(id: UUID = UUID(), method: EngineMethod, params: ProcessRequest) {
        precondition(method == .process)
        version = EngineWire.version
        self.id = id
        self.method = method
        payload = .process(params)
    }

    init(id: UUID = UUID(), method: EngineMethod, params: BatchStartRequest) {
        precondition(method == .batchStart)
        version = EngineWire.version
        self.id = id
        self.method = method
        payload = .batchStart(params)
    }

    init(id: UUID = UUID(), method: EngineMethod, params: BatchResumeRequest) {
        precondition(method == .batchResume)
        version = EngineWire.version
        self.id = id
        self.method = method
        payload = .batchResume(params)
    }

    init(id: UUID = UUID(), method: EngineMethod, params: BatchRetryRequest) {
        precondition(method == .batchRetry)
        version = EngineWire.version
        self.id = id
        self.method = method
        payload = .batchRetry(params)
    }

    init(id: UUID = UUID(), method: EngineMethod, params: CancelRequest) {
        precondition(method == .cancel)
        version = EngineWire.version
        self.id = id
        self.method = method
        payload = .cancel(params)
    }

    var scanRequest: ScanRequest? {
        guard case let .scan(request) = payload else { return nil }
        return request
    }

    var setupStatusRequest: SetupStatusRequest? {
        guard case let .setupStatus(request) = payload else { return nil }
        return request
    }

    var processRequest: ProcessRequest? {
        guard case let .process(request) = payload else { return nil }
        return request
    }

    var batchStartRequest: BatchStartRequest? {
        guard case let .batchStart(request) = payload else { return nil }
        return request
    }

    var batchResumeRequest: BatchResumeRequest? {
        guard case let .batchResume(request) = payload else { return nil }
        return request
    }

    var batchRetryRequest: BatchRetryRequest? {
        guard case let .batchRetry(request) = payload else { return nil }
        return request
    }

    var cancelRequest: CancelRequest? {
        guard case let .cancel(request) = payload else { return nil }
        return request
    }

    private enum CodingKeys: String, CodingKey {
        case version, id, method, params
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(version, forKey: .version)
        try container.encode(id, forKey: .id)
        try container.encode(method, forKey: .method)
        switch payload {
        case let .setupStatus(params):
            try container.encode(params, forKey: .params)
        case let .scan(params):
            try container.encode(params, forKey: .params)
        case let .process(params):
            try container.encode(params, forKey: .params)
        case let .batchStart(params):
            try container.encode(params, forKey: .params)
        case let .batchResume(params):
            try container.encode(params, forKey: .params)
        case let .batchRetry(params):
            try container.encode(params, forKey: .params)
        case let .cancel(params):
            try container.encode(params, forKey: .params)
        }
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        version = try container.decode(String.self, forKey: .version)
        id = try container.decode(UUID.self, forKey: .id)
        method = try container.decode(EngineMethod.self, forKey: .method)
        switch method {
        case .setupStatus, .templates:
            payload = .setupStatus(try container.decode(SetupStatusRequest.self, forKey: .params))
        case .scan:
            payload = .scan(try container.decode(ScanRequest.self, forKey: .params))
        case .process:
            payload = .process(try container.decode(ProcessRequest.self, forKey: .params))
        case .batchStart:
            payload = .batchStart(try container.decode(BatchStartRequest.self, forKey: .params))
        case .batchResume:
            payload = .batchResume(try container.decode(BatchResumeRequest.self, forKey: .params))
        case .batchRetry:
            payload = .batchRetry(try container.decode(BatchRetryRequest.self, forKey: .params))
        case .cancel:
            payload = .cancel(try container.decode(CancelRequest.self, forKey: .params))
        }
    }
}
