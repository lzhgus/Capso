import AccountKit
import SwiftUI

private struct DeviceDates: View {
    let device: CloudDevice

    var body: some View {
        let added = device.addedAt.formatted(date: .abbreviated, time: .omitted)
        let last = device.lastUsed.formatted(date: .abbreviated, time: .omitted)
        Group {
            if Calendar.current.isDateInToday(device.lastUsed) {
                Text("Added \(added) · Last used today")
            } else {
                Text("Added \(added) · Last used \(last)")
            }
        }
        .font(.system(size: 11))
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
    }
}

struct CloudDeviceCard: View {
    let list: DeviceList
    let actionsDisabled: Bool
    let action: (CloudSettingsContent.Action) -> Void
    @State private var editing: CloudDevice?
    @State private var removing: CloudDevice?
    @State private var name = ""

    var body: some View {
        SettingGroup(title: "Devices · \(list.devices.count) of \(list.deviceLimit)") {
            SettingCard {
                ForEach(list.devices) { device in
                    if device.id != list.devices.first?.id { Divider().padding(.leading, 14) }
                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 6) {
                                Text(verbatim: device.name).font(.system(size: 13)).lineLimit(1)
                                Button {
                                    name = device.name
                                    editing = device
                                } label: {
                                    Image(systemName: "pencil")
                                }
                                .buttonStyle(.plain).foregroundStyle(.secondary)
                                .disabled(actionsDisabled)
                                .accessibilityLabel("Rename Mac").help("Rename Mac")
                            }
                            DeviceDates(device: device)
                        }
                        Spacer()
                        if device.current {
                            Text("This Mac").foregroundStyle(.tint).font(.system(size: 12))
                        } else {
                            Button("Sign Out…") { removing = device }
                                .disabled(actionsDisabled)
                        }
                    }
                    .padding(.horizontal, 14).padding(.vertical, 10)
                }
            }
        }
        .sheet(item: $removing) { device in
            DeviceConfirmation(device: device, replacing: false, confirmDisabled: actionsDisabled) { action(.remove(device)) }
        }
        .sheet(item: $editing) { device in
            VStack(alignment: .leading, spacing: 14) {
                Text("Rename Mac").font(.headline)
                TextField("Rename Mac", text: $name)
                HStack {
                    Spacer()
                    Button("Cancel") { editing = nil }.keyboardShortcut(.cancelAction)
                    Button("Save") {
                        editing = nil
                        action(.rename(device, name))
                    }
                    .keyboardShortcut(.defaultAction)
                    .disabled(actionsDisabled || !(1...64).contains(CloudDevice.cleanName(name).unicodeScalars.count))
                }
            }
            .padding(20).frame(width: 360)
        }
    }
}

struct CloudDevicePicker: View {
    let list: DeviceList
    let offline: Bool
    let action: (CloudSettingsContent.Action) -> Void
    @State private var choice: UUID?
    @State private var confirming: CloudDevice?

    private var selected: CloudDevice? {
        list.devices.first { $0.id == choice } ?? list.suggested
    }

    var body: some View {
        SettingCard {
            VStack(alignment: .leading, spacing: 12) {
                if list.full {
                    Text("Choose a Mac to sign out").font(.headline)
                    Text("You’re already signed in on \(list.deviceLimit) Macs. Sign out on one to use Capso Cloud here.")
                        .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    ForEach(list.devices) { device in
                        if device.id != list.devices.first?.id { Divider() }
                        Button {
                            choice = device.id
                        } label: {
                            HStack(spacing: 10) {
                                let checked = selected?.id == device.id
                                Image(systemName: checked ? "largecircle.fill.circle" : "circle")
                                    .foregroundStyle(checked ? Color.accentColor : .secondary)
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(verbatim: device.name).lineLimit(1)
                                    DeviceDates(device: device)
                                }
                                Spacer()
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(selected?.id == device.id ? .isSelected : [])
                    }
                } else {
                    Text("You can now sign in without signing out another Mac.")
                }
                HStack {
                    Spacer()
                    Button("Cancel") { action(.signOut) }.keyboardShortcut(.cancelAction)
                    Button(list.full ? LocalizedStringKey("Continue…") : "Continue") {
                        if list.full { confirming = selected }
                        else { action(.replace(nil, list)) }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(offline || (list.full && selected == nil))
                }
            }
            .font(.system(size: 13))
            .padding(16)
        }
        .sheet(item: $confirming) { device in
            DeviceConfirmation(device: device, replacing: true) { action(.replace(device, list)) }
        }
    }
}

private struct DeviceConfirmation: View {
    let device: CloudDevice
    let replacing: Bool
    var confirmDisabled = false
    let confirm: () -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Sign out on \(device.name)?").font(.headline)
            DeviceDates(device: device)
            Text("Capso Cloud will sign out on that Mac and stop its current uploads. Links you’ve already shared will still work.")
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(replacing ? LocalizedStringKey("Sign Out and Continue") : "Sign Out") {
                    dismiss()
                    confirm()
                }
                .buttonStyle(.borderedProminent)
                .disabled(confirmDisabled)
            }.padding(.top, 8)
        }
        .padding(20).frame(width: 404)
    }
}

struct DeviceNotice: View {
    let title: LocalizedStringKey
    let detail: LocalizedStringKey

    static var removed: Self {
        Self(title: "This Mac was signed out",
             detail: "This Mac was removed from your account. Uploads have stopped. Links you’ve already shared will still work.")
    }

    static var keychain: Self {
        Self(title: "Capso can’t access your keychain",
             detail: "Unlock your keychain or allow Capso to access it, then try again. No new device was added.")
    }

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Circle().fill(.orange).frame(width: 7, height: 7).padding(.top, 5)
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.system(size: 13, weight: .semibold))
                Text(detail).font(.system(size: 12)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
        }
        .padding(14)
    }
}
