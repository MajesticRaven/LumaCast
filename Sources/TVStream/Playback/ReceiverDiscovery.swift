import Foundation

extension PlayerStore {
    // A cached endpoint can be reassigned between any two commands. Validate
    // both the UDN and the actual transport service before mutating it.
    func verifyTarget(_ target: RendererDevice, ticket: Int? = nil) async throws {
        if let ticket { try checked(ticket) }
        let current = try await UPnP.device(at: target.location)
        if let ticket { try checked(ticket) }
        guard current.id == target.id, current.controlURL == target.controlURL else {
            if device == target {
                device = nil
                devices.removeAll { $0 == target }
            }
            throw PlaybackError(L10n.text("A different TV is responding at the previous address."))
        }
    }

    func setDevicePickerVisible(_ visible: Bool) {
        guard visible != devicePickerVisible else { return }
        devicePickerVisible = visible
        nextDiscovery?.cancel()
        nextDiscovery = nil
        if visible {
            cancelNextEpisode()
            refreshDevices(pickerOnly: true)
        } else if pickerOwnsDiscovery {
            discovery?.cancel()
            discoveryID = nil
            discovery = nil
            pickerOwnsDiscovery = false
            discovering = false
        }
    }

    func refreshDevices() { refreshDevices(pickerOnly: false) }

    private func refreshDevices(pickerOnly: Bool) {
        guard canEditLibrary else { return }
        if discovering {
            // A launch or explicit refresh can join a picker-initiated scan.
            if !pickerOnly { pickerOwnsDiscovery = false }
            return
        }
        let scanID = UUID()
        discoveryID = scanID
        pickerOwnsDiscovery = pickerOnly
        nextDiscovery?.cancel()
        discovering = true
        discovery = Task { [self] in
            guard !Task.isCancelled else { return }
            do {
                let originalSelection = lastDeviceID
                var found = try await findReceivers(scanID)
                guard !Task.isCancelled else { return }
                if originalSelection != lastDeviceID, let device, !found.contains(where: { $0.id == device.id }) {
                    found.append(device)
                }
                found.sort { ($0.name, $0.id) < ($1.name, $1.id) }
                if devices != found { devices = found }
                if device == nil && message != L10n.text("A different TV is responding at the previous address.") {
                    if found.isEmpty && (phase == .idle || phase == .awaitingDevice) {
                        message = L10n.text("No TVs found. Check that your Mac and TV are on the same network and LumaCast has local network access.")
                    } else if !found.isEmpty && phase == .idle { message = "" }
                }
            } catch {
                if !Task.isCancelled && device == nil && phase == .idle {
                    message = Self.failureMessage(error, fallback: L10n.text("Couldn’t find a TV. Check your network connection."), event: "tv.discovery")
                }
            }
            guard !Task.isCancelled, !shuttingDown else { return }
            discovery = nil
            discoveryID = nil
            pickerOwnsDiscovery = false
            discovering = false
            // An open picker keeps finding receivers that are switched on later.
            // Playback and reconnect have their own receiver-specific checks.
            guard devicePickerVisible else { return }
            nextDiscovery = Task { [weak self] in
                try? await Task.sleep(nanoseconds: 15_000_000_000)
                if !Task.isCancelled { self?.refreshDevices(pickerOnly: true) }
            }
        }
    }

    private func foundReceiver(_ receiver: RendererDevice, scanID: UUID) {
        guard scanID == discoveryID, !Task.isCancelled, !shuttingDown else { return }
        if !devices.contains(receiver) {
            devices = (devices.filter { $0.id != receiver.id } + [receiver]).sorted { ($0.name, $0.id) < ($1.name, $1.id) }
        }
        if phase == .idle, device == nil { message = "" }
        guard receiver.id == (device?.id ?? lastDeviceID), phase != .awaitingDevice, receiver != device else { return }
        device = receiver
        fetchCapabilities(for: receiver)
        if lastDeviceLocation != receiver.location {
            lastDeviceLocation = receiver.location
            scheduleSave()
        }
    }

    func addDevice(at descriptionURL: URL) async throws -> RendererDevice {
        let found = try await UPnP.device(at: descriptionURL)
        guard !shuttingDown, !Task.isCancelled else { throw CancellationError() }
        if let i = devices.firstIndex(where: { $0.id == found.id }) { devices[i] = found }
        else { devices.append(found) }
        return found
    }

    func selectDevice(_ target: RendererDevice) {
        guard canEditLibrary else { return }
        discovery?.cancel()
        discoveryID = nil
        discovery = nil
        discovering = false
        if device != target { endSession(clearID: false) }
        device = target
        lastDeviceID = target.id
        lastDeviceLocation = target.location
        if phase == .awaitingDevice || phase == .idle || (phase == .paused && hosted == nil) {
            phase = currentID == nil ? .idle : .paused
            message = ""
        }
        fetchCapabilities(for: target)
        scheduleSave()
    }

    private func fetchCapabilities(for target: RendererDevice) {
        capabilitiesRequest?.cancel()
        guard protocolLists[target.id] == nil else { return }
        capabilitiesRequest = Task { [weak self] in
            guard let sink = try? await UPnP.protocols(target), !Task.isCancelled else { return }
            self?.protocolLists[target.id] = sink
        }
    }

    private func verifyRemembered(_ id: String?, at location: SSDPLocation?, scanID: UUID) async -> RendererDevice? {
        guard let id, let location, let verified = try? await UPnP.device(at: location),
              !Task.isCancelled, discoveryID == scanID, lastDeviceID == id, lastDeviceLocation == location else { return nil }
        guard verified.id == id else {
            if device?.location == location {
                device = nil
                message = L10n.text("A different TV is responding at the previous address.")
            }
            return nil
        }
        foundReceiver(verified, scanID: scanID)
        return verified
    }

    private func findReceivers(_ scanID: UUID) async throws -> [RendererDevice] {
        // A remembered address is useful even when multicast is delayed or unavailable.
        async let remembered = verifyRemembered(lastDeviceID, at: lastDeviceLocation, scanID: scanID)
        var found: [RendererDevice] = []
        var discoveryError: Error?
        do { found = try await UPnP.discover { [weak self] device in await self?.foundReceiver(device, scanID: scanID) } }
        catch { discoveryError = error }
        try Task.checkCancellation()
        if let verified = await remembered, verified.id == lastDeviceID,
           !found.contains(where: { $0.id == verified.id }) {
            found.append(verified)
        }
        try Task.checkCancellation()
        if found.isEmpty, let discoveryError { throw discoveryError }
        return found
    }
}
