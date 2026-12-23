#if canImport(Network)
import dnssd
import Foundation
import HarcClientStore
import HarcProtocol
import HarcTransfer
import Network

/// The service instance and TXT record are hints. Use the SRV target, never
/// the instance name or NWConnection's numeric remote endpoint, for both TLS
/// connections. Only the upload connection ever sees the PUT credential.
struct HarcBackgroundUploadRouteV1: Equatable, Sendable {
    let target: String
    let controlPort: UInt16
    let uploadPort: UInt16

    init?(target: String, controlPort: UInt16, uploadPort: UInt16) {
        guard target.utf8.allSatisfy({ $0 < 128 }) else { return nil }
        var host = target.lowercased()
        if host.hasSuffix(".") { host.removeLast() }
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        guard controlPort > 0, uploadPort > 0, controlPort != uploadPort,
              host.utf8.count <= 253, labels.count >= 2, labels.last == "local",
              labels.dropLast().allSatisfy({ label in
                  (1...63).contains(label.utf8.count) && label.first != "-" && label.last != "-"
                      && label.utf8.allSatisfy { (97...122).contains($0) || (48...57).contains($0) || $0 == 45 }
              }) else { return nil }
        self.target = host
        self.controlPort = controlPort
        self.uploadPort = uploadPort
    }
}

struct HarcBackgroundRouteRecoveryV1: Sendable {
    typealias Route = HarcBackgroundUploadRouteV1
    struct Verified: Sendable {
        let route: Route
        let info: HarcValidatedHostBootstrapInfo
    }

    typealias Found = @Sendable (Verified) -> Void
    let find: @Sendable (RecordingHostTrustBinding, @escaping Found) async -> Void
    var timeout: Duration = .seconds(5)

    // One deadline for browse, SRV resolution and pinned bootstrap combined.
    // A late result has no scheduling authority, even if an RPC ignores cancel.
    func recover(for trust: RecordingHostTrustBinding) async -> Verified? {
        let (results, output) = AsyncStream<Verified>.makeStream()
        let search = Task {
            await find(trust) { match in
                if match.info.hostTrust == trust { output.yield(match) }
            }
            output.finish()
        }
        let timer = Task {
            try? await Task.sleep(for: timeout)
            output.finish()
        }
        defer {
            search.cancel()
            timer.cancel()
        }
        var iterator = results.makeAsyncIterator()
        return await iterator.next()
    }

    static func production(store: HarcTransferStore) -> Self {
        Self { trust, found in
            let browser = HarcBonjourDiscoveryBrowserV1()
            guard let events = try? await browser.start() else { return }
            await browse(events, found: found) { candidate in
                guard let route = await BackgroundSRVLookup.resolve(candidate),
                      !Task.isCancelled else { return nil }
                return await verify(route, trust: trust, store: store)
            }
            await browser.cancel()
        }
    }

    // A stalled service from the first snapshot must not hide the adopted
    // Host in a later one. Bound the total attempts across all snapshots.
    static func browse(
        _ events: AsyncStream<HarcBonjourDiscoveryEventV1>, found: @escaping Found,
        probe: @escaping @Sendable (HarcUntrustedBonjourCandidateV1) async -> Verified?
    ) async {
        var attempted: [HarcUntrustedBonjourCandidateV1] = []
        await withDiscardingTaskGroup { group in
            for await event in events {
                guard !Task.isCancelled else { break }
                guard case .snapshot(let snapshot) = event else { continue }
                for candidate in snapshot.candidates {
                    guard attempted.count < 8 else { break }
                    guard candidate.hints.protocolMajor == 1, candidate.hints.protocolMinor == 0,
                          candidate.hints.uploadPortHint != nil,
                          candidate.domain == "local." || candidate.domain == "local",
                          !attempted.contains(candidate) else { continue }
                    attempted.append(candidate)
                    group.addTask {
                        if let result = await probe(candidate), !Task.isCancelled { found(result) }
                    }
                }
                if attempted.count == 8 { break }
            }
        }
    }

    private static func verify(
        _ route: Route, trust: RecordingHostTrustBinding, store: HarcTransferStore
    ) async -> Verified? {
        let verifier = HarcTransportTrustCoordinator(
            adoptedPersistence: HarcTransferStoreTransportTrustPersistenceV1(store: store))
        guard let connection = try? await HarcPinnedGRPCConnection.connect(
            host: route.target, port: Int(route.controlPort), trustCoordinator: verifier
        ) else { return nil }
        let info = await withTaskCancellationHandler {
            try? await HarcBootstrapClient(
                rpc: connection,
                capabilityPolicy: HarcCapabilityPolicyV1(
                    supportedFeatureIDs: [],
                    supportedDescriptorSchemaIDs: [ChunkDescriptorSchema.v1.rawValue],
                    supportedEncodings: [.cafALAC]),
                sasDictionary: HarcSASDictionaryV1.bundled()
            ).getHostInfo(expectation: HarcBootstrapTrustExpectation(hostTrust: trust))
        } onCancel: {
            Task { await connection.shutdownImmediately() }
        }
        await connection.shutdownImmediately()
        return info.map { Verified(route: route, info: $0) }
    }
}

// Resolve the exact NWBrowser service on its interface using system DNS-SD.
// The serial queue owns the reference and callback context through deallocation.
private final class BackgroundSRVLookup: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.harc.background-srv")
    private var service: DNSServiceRef?
    private let output: AsyncStream<HarcBackgroundUploadRouteV1>.Continuation
    private let uploadPort: UInt16

    private init(output: AsyncStream<HarcBackgroundUploadRouteV1>.Continuation, uploadPort: UInt16) {
        self.output = output
        self.uploadPort = uploadPort
    }

    static func resolve(_ candidate: HarcUntrustedBonjourCandidateV1) async -> HarcBackgroundUploadRouteV1? {
        guard case let .service(name, type, domain, interface) = candidate.endpoint,
              let port = candidate.hints.uploadPortHint else { return nil }
        let (stream, output) = AsyncStream<HarcBackgroundUploadRouteV1>.makeStream()
        let lookup = BackgroundSRVLookup(output: output, uploadPort: port)
        lookup.queue.async {
            let status = DNSServiceResolve(
                &lookup.service, 0, UInt32(interface?.index ?? 0), name, type, domain,
                { _, _, _, error, _, target, port, _, _, context in
                    guard let context else { return }
                    let lookup = Unmanaged<BackgroundSRVLookup>.fromOpaque(context).takeUnretainedValue()
                    if error == kDNSServiceErr_NoError, let target,
                       let host = String(validatingCString: target),
                       let route = HarcBackgroundUploadRouteV1(
                           target: host, controlPort: UInt16(bigEndian: port), uploadPort: lookup.uploadPort) {
                        lookup.output.yield(route)
                    }
                    lookup.output.finish()
                }, Unmanaged.passUnretained(lookup).toOpaque())
            guard status == kDNSServiceErr_NoError, let service = lookup.service,
                  DNSServiceSetDispatchQueue(service, lookup.queue) == kDNSServiceErr_NoError else {
                output.finish()
                return
            }
        }
        defer {
            lookup.queue.async {
                if let service = lookup.service { DNSServiceRefDeallocate(service) }
            }
        }
        var iterator = stream.makeAsyncIterator()
        return await iterator.next()
    }
}
#endif
