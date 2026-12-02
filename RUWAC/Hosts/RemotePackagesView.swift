import SwiftUI

enum RemotePackagesDestination: Hashable {
    case packages
}

struct RemotePackagesView: View {
    private struct Checked {
        let status: RemotePackageStatus
        let connection: SavedSSHTransport
    }

    private struct Pending: Identifiable {
        let review: PackageReview
        let connection: SavedSSHTransport
        var id: UUID { review.id }
    }

    let host: SavedHost
    let access: SavedHostAccess
    @Environment(\.scenePhase) private var scenePhase
    @State private var reviewed: Pending?
    @State private var confirming = false
    @State private var active: Pending?
    @State private var receipt: RemotePackageReceipt?
    @State private var issue: String?
    @State private var recheckRequired = false

    var body: some View {
        SavedHostRead(host: host, access: access, title: "RUWAC Packages", loadTitle: "Check Host Packages",
                      loadingTitle: "Checking Fedora Packages…", failureTitle: "Couldn’t Check Packages",
                      loadValue: { connection in
                          Checked(status: try await connection.inspectRemotePackages(), connection: connection)
                      }) { checked, refresh in
            Form {
                Section("SSH Host") {
                    Text(verbatim: host.login)
                    Text(verbatim: host.fingerprint).font(.caption.monospaced())
                }
                Section("Package Status") {
                    if checked.status.supported {
                        Text(checked.status.managed ? "Managed by Fedora packages" :
                                (checked.status.installed ? "RUWAC is installed" : "RUWAC is missing"))
                        let operation: PackageReviewOperation = checked.status.installed ? .maintain : .install
                        Button(checked.status.installed ? "Review Package Maintenance" : "Review Installation") {
                            reviewed = Pending(review: PackageReview(verifiedHost: host, operation: operation),
                                               connection: checked.connection)
                            confirming = true
                        }
                        .disabled(active != nil || recheckRequired)
                    } else {
                        Text("The shared Fedora COPR has no supported build for this host.")
                    }
                    Button("Check Again") {
                        recheckRequired = false
                        refresh()
                    }
                    .disabled(active != nil)
                }
                if active != nil { ProgressView("Running Approved Package Operation…") }
                if let receipt { Text(verbatim: receipt.status) }
                if let issue { Text(verbatim: issue).foregroundStyle(.secondary) }
            }
        }
        .navigationBarBackButtonHidden(active != nil)
        .confirmationDialog("Run the reviewed package operation?", isPresented: $confirming,
                            titleVisibility: .visible, presenting: reviewed) { pending in
            Button(pending.review.operation == .install ? "Install RUWAC" : "Maintain RUWAC Packages") {
                guard scenePhase == .active, active == nil, reviewed?.id == pending.id else { return }
                reviewed = nil
                issue = nil
                receipt = nil
                active = pending
            }
            Button("Cancel", role: .cancel) { reviewed = nil }
        } message: { _ in
            Text("On \(host.login), RUWAC uses the shared zvegelj/apps COPR and this account’s passwordless sudo policy. It keeps existing terminals running.")
        }
        .task(id: active?.id) {
            guard let active else { return }
            defer {
                if self.active?.id == active.id {
                    self.active = nil
                    recheckRequired = true
                }
            }
            do {
                receipt = try await active.connection.applyReviewedPackages(active.review)
            } catch let error as RemotePackageError {
                issue = error.localizedDescription
            } catch {
                issue = RemotePackageError.unconfirmed.localizedDescription
            }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .background { confirming = false; reviewed = nil }
        }
    }
}
