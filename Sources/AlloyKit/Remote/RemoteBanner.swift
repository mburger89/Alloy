import AlloyCore
import Foundation
import MetalUI

/// The line under the title island of a remote window while it is not simply connected: connecting, reconnecting (with
/// "Retry now"), can't connect (Retry), stopping or stopped (Reconnect), taken over by another Mac (Reopen here), or a
/// Stop Server that could not reach the host (Retry). Styled as `UpdateBanner` and `FilePanelNotice`. Reads only the
/// `RemoteWindow`, so nothing else re-runs when the connection changes; a connected window draws nothing.
struct RemoteBanner: Component, Equatable {
    let remote: RemoteWindow
    let style: AppearanceStyle
    @Environment(\.clipboard) var clipboard

    nonisolated static func == (a: Self, b: Self) -> Bool { a.remote === b.remote && a.style == b.style }

    var content: some ElementGroup {
        let _ = BodyProbe.hit("RemoteBanner")
        let remote = remote, style = style, clipboard = clipboard
        // Copy puts the sudo command on the clipboard; every other button is the window's.
        let press: (RemoteWindow.Banner.Action) -> Void = { action in
            if action == .copyCommand { _ = clipboard.write(remote.lingerCommand) } else { remote.perform(action) }
        }
        if let banner = remote.banner {
            HStack(spacing: Pixels(8)) {
                Image(systemName: "server.rack").font(.system(size: 11)).foregroundColor(.warningInk).accessibilityHidden(true)
                Text(verbatim: banner.text).font(size: 11).foregroundColor(.warningInk).lineLimit(2)
                    .accessibilityIdentifier("remote-banner-text")
                Spacer()
                if let action = banner.action {
                    Button(action.title) { press(action) }
                        .buttonStyle(PillButtonStyle(style: style))
                        .accessibilityIdentifier("remote-banner-action")
                }
                if let alternate = banner.alternate {
                    Button(alternate.title) { press(alternate) }
                        .buttonStyle(PillButtonStyle(style: style))
                        .accessibilityIdentifier("remote-banner-alternate")
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(inset(12, 6))
            .background(.warningTint)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("remote-banner")
            .padding(Edges(top: Pixels(0), right: Pixels(Float(style.gutter)), bottom: Pixels(Float(style.gutter)),
                           left: Pixels(Float(style.gutter))))
        }
    }
}

/// What a remote window adds that draws nothing: the OS window title (`<alias>: <folder>`) and Stop Server's confirmation.
struct RemoteWindowChrome: Component, Equatable {
    let remote: RemoteWindow

    nonisolated static func == (a: Self, b: Self) -> Bool { a.remote === b.remote }

    var content: some ElementGroup {
        let remote = remote
        Spacer()
            .frame(width: Pixels(0), height: Pixels(0))
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .navigationTitle(remote.windowTitle)
            .alert("Stop the server on \(remote.alias)?",
                   isPresented: Binding(get: { remote.confirmingStop }, set: { if !$0 { remote.cancelStopServer() } })) {
                Button("Stop Server", role: .destructive) { remote.confirmStopServer() }
                    .accessibilityIdentifier("remote-stop-confirm")
                Button("Cancel", role: .cancel) { remote.cancelStopServer() }
                    .accessibilityIdentifier("remote-stop-cancel")
            } message: {
                Text(verbatim: remote.stopServerMessage)
            }
            .alert("No sessions are running on \(remote.alias).",
                   isPresented: Binding(get: { remote.noSessionsNotice }, set: { if !$0 { remote.dismissNoSessions() } })) {
                Button("OK") { remote.dismissNoSessions() }
                    .accessibilityIdentifier("remote-no-sessions-ok")
            }
            .alert("Stop \(RemoteGating.sessions(remote.confirmingStopSessions ?? 0)) running on \(remote.alias)?",
                   isPresented: Binding(get: { remote.confirmingStopSessions != nil }, set: { if !$0 { remote.cancelStopSessions() } })) {
                Button("Stop Sessions", role: .destructive) { remote.confirmStopSessions() }
                    .accessibilityIdentifier("remote-stop-sessions-confirm")
                Button("Cancel", role: .cancel) { remote.cancelStopSessions() }
                    .accessibilityIdentifier("remote-stop-sessions-cancel")
            } message: {
                Text(verbatim: "Their processes end and unsaved terminal work is lost.")
            }
    }
}
