import Foundation
import Network
import SwiftUI
import OtoniCore

/// App-wide state: which Mac we're talking to and its connection.
@MainActor
final class AppModel: ObservableObject {
    let identity = ClientIdentity()
    @Published private(set) var connection: HostConnection?
    @Published var pairingError: String?
    /// A pairing link opened from outside the app, waiting for the user to confirm the Mac it names.
    @Published var pendingInvite: PairingInvite?
    @AppStorage("selectedHostId") private var selectedHostId: String = ""

    private let monitor = NWPathMonitor()
    private var lastPath: NWPath?

    init() {
        monitor.pathUpdateHandler = { [weak self] path in
            Task { @MainActor in
                guard let self, path != self.lastPath else { return }
                let initial = self.lastPath == nil
                self.lastPath = path
                guard !initial, path.status == .satisfied,
                      AccountPreview.isApproved(AccountStore.shared) else { return }
                self.connection?.checkPath()
            }
        }
        monitor.start(queue: .main)
    }

    deinit { monitor.cancel() }

    var hosts: [PairedHost] { identity.hosts }
    var currentHost: PairedHost? { connection?.host }

    /// Connects to the last-used Mac, or the only one.
    func autoConnect() {
        identity.mergeCloudHosts()
        if let c = connection {
            if c.isActive { c.checkPath() } else if c.allowAutomaticConnect { c.connect() }
            return
        }
        guard let host = identity.hosts.first(where: { $0.id == selectedHostId }) ?? identity.hosts.first else { return }
        select(host)
    }

    func select(_ host: PairedHost) {
        connection?.disconnect()
        selectedHostId = host.id
        let c = HostConnection(host: host, identity: identity)
        connection = c
        c.connect()
    }

    func forget(_ host: PairedHost) {
        if connection?.host.id == host.id {
            connection?.disconnect()
            connection = nil
        }
        identity.remove(host.id)
        objectWillChange.send()
    }

    /// `confirm`: the link came from outside the app (another app or the system Camera could have opened it),
    /// so ask before pairing. Links entered inside C3 pair straight away.
    func handle(url: URL, confirm: Bool = false) {
        guard let invite = PairingInvite(url: url) else {
            pairingError = "That pairing link isn't valid."
            return
        }
        if confirm { pendingInvite = invite } else { select(identity.add(invite)) }
    }

    func confirmPendingInvite() {
        guard let invite = pendingInvite else { return }
        pendingInvite = nil
        select(identity.add(invite))
    }

    // MARK: Actions

    func send(_ event: InputEvent) { connection?.send(event) }
}
