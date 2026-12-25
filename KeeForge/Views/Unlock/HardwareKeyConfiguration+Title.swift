extension HardwareKeyConfiguration {
    /// The unlock pickers' name for this key choice.
    var title: String {
        switch (transport, slot) {
        case (.nfc, .one): String(localized: "YubiKey via NFC, Slot 1")
        case (.nfc, .two): String(localized: "YubiKey via NFC, Slot 2")
        case (.usb, .one): String(localized: "YubiKey via USB, Slot 1")
        case (.usb, .two): String(localized: "YubiKey via USB, Slot 2")
        }
    }

    /// Shown wherever a database starts to need a YubiKey: a slot's secret
    /// cannot be read back, so a lost key without a copy is final.
    static var lossWarning: String {
        String(localized: "If you lose the YubiKey, you lose the database. First set up a second YubiKey with the same secret, or keep a copy of the secret somewhere safe.")
    }

    /// What opens a database saved without a master password.
    static func unlockRequirementWithoutPassword(hasKeyFile: Bool, hasHardwareKey: Bool) -> String {
        guard hasHardwareKey else {
            return String(localized: "The database will require only the key file to unlock. Anyone with the key file can open it.")
        }
        return hasKeyFile
            ? String(localized: "The database will require only the key file and the YubiKey to unlock. Anyone who has both can open it.")
            : String(localized: "The database will require only the YubiKey to unlock. Anyone who has the YubiKey can open it.")
    }

    /// Every slot on each transport offered, plus `current` even when this
    /// device lacks its transport, so a picker can show it.
    static func pickerOptions(
        transports: [Transport],
        current: HardwareKeyConfiguration?
    ) -> [HardwareKeyConfiguration] {
        var options = transports.flatMap { transport in
            Slot.allCases.map { HardwareKeyConfiguration(transport: transport, slot: $0) }
        }
        if let current, options.contains(current) == false {
            options.append(current)
        }
        return options
    }
}
