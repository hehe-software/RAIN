// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit
import SwiftUI

/// Settings ▸ Agents (mac-agent-bridge D2, D11): the switch, the agents the owner added
/// with the command each one needs, and what agents did.
struct AgentsSettingsPane: View {
    let bridge: AgentBridge
    let profiles: () -> [(id: UUID, name: String)]
    let canInteract: () -> Bool

    var body: some View {
        SettingsPane(.agents) {
            AgentSwitchSection(bridge: bridge, canInteract: canInteract)
            AgentRegistrationsSection(bridge: bridge, profiles: profiles, canInteract: canInteract)
            AgentTestingSection(bridge: bridge, canInteract: canInteract)
            AgentActivitySection(log: bridge.log)
        }
    }
}

private struct AgentSwitchSection: View {
    let bridge: AgentBridge
    let canInteract: () -> Bool
    @State private var busy = false

    var body: some View {
        Section {
            Toggle(isOn: Binding(
                get: { bridge.isEnabled },
                set: { on in
                    guard canInteract(), !busy else { return }
                    busy = true
                    Task { await bridge.setEnabled(on); busy = false }
                }
            )) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(SettingsEntry.agentsSwitch.title)
                    Text("Agents you add below can open pages in a session of their own, read them and take pictures, signed in to the sites you're signed in to in that profile. Rain asks you before an agent's first call, never takes your focus, and never shows them private windows or what password, card and one-time-code fields hold.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .disabled(busy)
            .accessibilityIdentifier("agents.switch")
            .settingsAnchor(.agentsSwitch)
            if let problem = bridge.problem {
                Text(problem)
                    .font(.callout)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

/// The test kit (mac-agent-bridge D28–D35): agents test web apps running on this Mac in
/// test tabs, and the hosts besides the built-in local ones where they may.
private struct AgentTestingSection: View {
    let bridge: AgentBridge
    let canInteract: () -> Bool
    @State private var draft = ""
    @State private var refused = false
    @State private var busy = false

    var body: some View {
        Section("Testing Local Sites") {
            Toggle(isOn: Binding(
                get: { bridge.testKitEnabled },
                set: { on in
                    guard canInteract() else { return }
                    bridge.setTestKit(enabled: on)
                }
            )) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(SettingsEntry.agentsTesting.title)
                    Text("Agents can open a web app you run on this Mac (localhost, 127.0.0.1, .localhost and .test names, and the hosts below) in test tabs, and run scripts, use CSS selectors and read the console there, instead of starting Chrome. Test tabs have cookies and storage of their own, never your sign-ins, stay on these addresses, and close when the agent disconnects or you stop it.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .disabled(!bridge.isEnabled)
            .accessibilityIdentifier("agents.testKit")
            .settingsAnchor(.agentsTesting)
            ForEach(bridge.state.testOrigins, id: \.self) { pattern in
                HStack {
                    Text(pattern).font(.body.monospaced())
                    Spacer()
                    Button("Remove") {
                        guard canInteract() else { return }
                        bridge.removeTestOrigin(pattern)
                    }
                }
            }
            HStack {
                TextField("Another host, such as myapp.internal or *.dev.example", text: $draft)
                    .onSubmit(add)
                    .accessibilityIdentifier("agents.testHost")
                Button("Add", action: add)
                    .disabled(draft.trimmingCharacters(in: .whitespaces).isEmpty || busy)
            }
            .disabled(!bridge.isEnabled || !bridge.testKitEnabled)
            if refused {
                Text("Give a host name or address without a scheme, port or path; a * covers names under a domain you own, never a whole top-level domain.")
                    .font(.callout)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func add() {
        guard canInteract(), !busy else { return }
        guard AgentTestOrigins.pattern(from: draft) != nil else {
            refused = true
            return
        }
        busy = true
        refused = false
        Task {
            // Widening where scripts may run asks for Touch ID or the login password.
            if await bridge.addTestOrigin(draft) { draft = "" }
            busy = false
        }
    }
}

private struct AgentRegistrationsSection: View {
    let bridge: AgentBridge
    let profiles: () -> [(id: UUID, name: String)]
    let canInteract: () -> Bool
    @State private var adding: AgentRegistration.Kind?

    var body: some View {
        Section("Agents") {
            if bridge.state.registrations.isEmpty {
                Text("Add Claude Code or Codex, then paste the command Rain shows into a terminal.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            ForEach(bridge.state.registrations) { registration in
                AgentRegistrationRow(bridge: bridge, registration: registration, profiles: profiles, canInteract: canInteract)
            }
            if let kind = adding {
                AgentAddForm(kind: kind, profiles: profiles()) { label, profile in
                    if canInteract() { bridge.addRegistration(kind: kind, label: label, profileID: profile) }
                    adding = nil
                } cancel: {
                    adding = nil
                }
                .settingsAnchor(.agentsList)
            } else {
                Menu(SettingsEntry.agentsList.title) {
                    ForEach(AgentRegistration.Kind.allCases, id: \.self) { kind in
                        Button(kind.title) { adding = kind }
                    }
                }
                .fixedSize()
                .accessibilityIdentifier("agents.add")
                .settingsAnchor(.agentsList)
            }
        }
    }
}

/// The agent's name and the profile it browses in, asked before it is added (D2).
private struct AgentAddForm: View {
    let kind: AgentRegistration.Kind
    let profiles: [(id: UUID, name: String)]
    let add: (String, UUID) -> Void
    let cancel: () -> Void
    @State private var label: String
    @State private var profile: UUID?

    init(kind: AgentRegistration.Kind, profiles: [(id: UUID, name: String)],
         add: @escaping (String, UUID) -> Void, cancel: @escaping () -> Void) {
        self.kind = kind
        self.profiles = profiles
        self.add = add
        self.cancel = cancel
        _label = State(initialValue: kind.title)
        _profile = State(initialValue: profiles.first?.id)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            TextField("Name", text: $label)
            if profiles.count > 1 {
                Picker("Profile", selection: $profile) {
                    ForEach(profiles, id: \.id) { entry in Text(entry.name).tag(Optional(entry.id)) }
                }
            }
            Text("It will browse signed in to the sites you're signed in to in this profile.")
                .font(.callout)
                .foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("Cancel", action: cancel)
                Button("Add") { if let profile { add(label, profile) } }
                    .disabled(profile == nil || label.trimmingCharacters(in: .whitespaces).isEmpty)
                    .keyboardShortcut(.defaultAction)
            }
        }
    }
}

private struct AgentRegistrationRow: View {
    let bridge: AgentBridge
    let registration: AgentRegistration
    let profiles: () -> [(id: UUID, name: String)]
    let canInteract: () -> Bool

    private var remembered: RememberedAgent? {
        bridge.state.remembered.first { $0.registrationID == registration.id }
    }

    private var connected: Bool {
        bridge.admitted.contains { $0.registrationID == registration.id }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(registration.label).font(.headline)
                if connected {
                    Text("Connected").font(.caption).foregroundStyle(.green)
                }
                Spacer()
                Button("Remove", role: .destructive) {
                    guard canInteract() else { return }
                    bridge.removeRegistration(registration.id)
                }
            }
            if profiles().count > 1, let name = bridge.profileName(registration.profileID) {
                Text("Profile: \(name)").font(.callout).foregroundStyle(.secondary)
            }
            AgentCommandRow(command: bridge.command(for: registration))
            if let remembered {
                HStack {
                    Text(remembered.suspended ? "Always allow is paused until you allow it again." : "Always allowed for its own session.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Forget") {
                        guard canInteract() else { return }
                        bridge.forgetRemembered(registration.id)
                    }
                }
            }
        }
        .padding(.vertical, 2)
    }
}

private struct AgentCommandRow: View {
    let command: String
    @State private var copied = false

    var body: some View {
        HStack(alignment: .top) {
            Text(command)
                .font(.system(.caption, design: .monospaced))
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            Button(copied ? "Copied" : "Copy") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(command, forType: .string)
                copied = true
            }
        }
    }
}

private struct AgentActivitySection: View {
    let log: AgentActivityLog
    @State private var entries: [AgentActivityLog.Entry] = []

    var body: some View {
        Section(SettingsEntry.agentsActivity.title) {
            Group {
                if entries.isEmpty {
                    Text("Nothing yet. Rain keeps 30 days: the agent, the tool, the site and the result, never what a page says.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 3) {
                            ForEach(Array(entries.prefix(200).enumerated()), id: \.offset) { _, entry in
                                AgentActivityLine(entry: entry)
                            }
                        }
                    }
                    .frame(height: 160)
                }
            }
            .settingsAnchor(.agentsActivity)
            HStack {
                Button("Refresh") { entries = log.entries() }
                Button("Clear") {
                    log.clear()
                    entries = []
                }
                .disabled(entries.isEmpty)
            }
        }
        .onAppear { entries = log.entries() }
    }
}

private struct AgentActivityLine: View {
    let entry: AgentActivityLog.Entry

    var body: some View {
        HStack(spacing: 6) {
            Text(entry.time, format: .dateTime.month(.abbreviated).day().hour().minute())
                .foregroundStyle(.secondary)
            Text(entry.agent)
            Text(entry.event).foregroundStyle(.secondary)
            if let host = entry.host { Text(host) }
            Spacer()
            Text(entry.result).foregroundStyle(entry.result == "ok" ? Color.secondary : Color.orange)
        }
        .font(.caption)
    }
}
