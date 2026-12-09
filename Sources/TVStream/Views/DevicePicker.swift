import SwiftUI

struct DevicePicker: View {
    @ObservedObject var store: PlayerStore
    @Binding var devicePicker: Bool
    let chooseDevice: (RendererDevice) -> Void
    @ViewState private var manualDevice = false
    @ViewState private var deviceAddress = ""
    @ViewState private var deviceError = ""
    @ViewState private var loadingAddress = false
    @ViewState private var connection: Task<Void, Never>?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(L10n.text("TVs on your network")).font(.headline)
                Spacer()
                if store.discovering { ProgressView().controlSize(.small) }
                else {
                    Button { store.refreshDevices() } label: { Image(systemName: "arrow.clockwise") }
                        .buttonStyle(.borderless).help(L10n.text("Search again"))
                        .accessibilityLabel(L10n.text("Search again"))
                }
            }
            if store.devices.isEmpty {
                Text(store.discovering ? L10n.text("Finding TVs…") : L10n.text("No TVs found"))
                    .font(.subheadline.weight(.medium))
                if !store.discovering {
                    Text(L10n.text("Check that your Mac and TV are on the same network. Allow LumaCast to access the local network in macOS Settings."))
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            } else {
                ScrollView {
                    VStack(spacing: 3) {
                        ForEach(store.devices) { device in
                            Button {
                                chooseDevice(device)
                            } label: {
                                HStack(spacing: 10) {
                                    Image(systemName: "tv").font(.title3)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(device.name).font(.body.weight(.medium))
                                        if !device.model.isEmpty && device.model != device.name {
                                            Text(device.model).font(.caption).foregroundStyle(.secondary)
                                        }
                                    }
                                    Spacer()
                                    if device.id == store.device?.id {
                                        Image(systemName: "checkmark").foregroundStyle(Color.accentColor)
                                    }
                                }
                                .contentShape(Rectangle()).padding(.vertical, 7)
                            }.buttonStyle(.plain)
                        }
                    }
                }.frame(height: min(218, CGFloat(store.devices.count) * 52))
            }
            Divider()
            DisclosureGroup(L10n.text("Connect by address"), isExpanded: $manualDevice) {
                VStack(alignment: .leading, spacing: 8) {
                    TextField(L10n.text("UPnP description URL"), text: $deviceAddress, prompt: Text("http://…/description.xml"))
                        .textFieldStyle(.roundedBorder).onSubmit { connectByAddress() }
                        .accessibilityLabel(L10n.text("UPnP description URL"))
                    if !deviceError.isEmpty {
                        Text(deviceError).font(.caption).foregroundStyle(.red)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Button(loadingAddress ? L10n.text("Connecting…") : L10n.text("Connect")) { connectByAddress() }
                        .disabled(loadingAddress || deviceAddress.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }.padding(.top, 6)
            }.font(.caption)
        }.padding(17).frame(width: 320)
            .onAppear { store.setDevicePickerVisible(true) }
            .onDisappear {
                connection?.cancel()
                store.setDevicePickerVisible(false)
            }
    }

    private func connectByAddress() {
        guard !loadingAddress else { return }
        let raw = deviceAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: raw), url.host != nil, let scheme = url.scheme, ["http", "https"].contains(scheme.lowercased()) else {
            deviceError = L10n.text("Enter the full UPnP description URL, including http:// or https://.")
            return
        }
        loadingAddress = true
        deviceError = ""
        connection = Task { @MainActor in
            defer { loadingAddress = false }
            do {
                let device = try await store.addDevice(at: url)
                if devicePicker, !Task.isCancelled { chooseDevice(device) }
            } catch {
                if !Task.isCancelled {
                    deviceError = PlayerStore.failureMessage(error, fallback: L10n.text("Could not connect to the TV. Check the address."))
                }
            }
        }
    }
}
