import Foundation

// mDNS/Bonjour advertisement. Port of the legacy Node engine's src/discovery.ts,
// using Foundation's NetService instead of the `bonjour-service` npm package.
// Clients browse for `_yuki._tcp`.

/// mDNS service type — advertises as `_yuki._tcp`.
public let yukiServiceType = "yuki"

public struct AdvertiseOpts {
    public let port: Int
    public let version: String   // surfaced in TXT so clients can check compat
    public let name: String?     // instance name; defaults to "Yuki Helper"
    public let host: String?     // informational, TXT only

    public init(port: Int, version: String, name: String? = nil, host: String? = nil) {
        self.port = port
        self.version = version
        self.name = name
        self.host = host
    }
}

/// The Bonjour service descriptor. Pure (no network) so it can be unit tested.
public struct ServiceConfig: Equatable {
    public let name: String
    public let type: String            // "yuki"
    public let fullType: String        // "_yuki._tcp." (the NetService type string)
    public let proto: String           // "tcp"
    public let port: Int
    public let txt: [String: String]
}

/// Build the service descriptor. type `yuki` + protocol `tcp` → `_yuki._tcp`.
public func buildServiceConfig(_ opts: AdvertiseOpts) -> ServiceConfig {
    var txt = ["version": opts.version]
    if let host = opts.host { txt["host"] = host }
    return ServiceConfig(
        name: opts.name ?? "Yuki Helper",
        type: yukiServiceType,
        fullType: "_\(yukiServiceType)._tcp.",
        proto: "tcp",
        port: opts.port,
        txt: txt)
}

/// Advertises the Helper on the LAN via mDNS (NetService). The publish/stop glue
/// is thin over Foundation and exercised in real Mac 对拍 rather than unit tests
/// (mDNS needs multicast UDP 5353 + a run loop).
public final class HelperAdvertisement: NSObject {
    private let service: NetService

    public init(_ opts: AdvertiseOpts) {
        let cfg = buildServiceConfig(opts)
        service = NetService(domain: "", type: cfg.fullType,
                             name: cfg.name, port: Int32(cfg.port))
        super.init()
        service.setTXTRecord(NetService.data(fromTXTRecord: cfg.txt.mapValues { Data($0.utf8) }))
    }

    public func start() { service.publish() }
    public func stop() { service.stop() }
}
