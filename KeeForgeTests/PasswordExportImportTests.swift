import CryptoKit
import Foundation
import XCTest
@testable import KeeForge

/// Exports of other apps, made up here in the layout of the real ones.
final class PasswordExportImportTests: XCTestCase {
    // MARK: - Proton Pass

    func testProtonPassZipBringsEveryItemTypeWithVaultsFoldersFavoritesAndDates() throws {
        let zip = ZipFixture()
            .adding("Proton Pass/data.json", try ProtonFixture.json(vaults: [
                "share1": ProtonFixture.vault("Personal", description: "Everyday things", folders: [
                    // The child comes first and one parent is missing, as real exports allow.
                    ["folderId": "f2", "parentFolderId": "f1", "name": "Banks"],
                    ["folderId": "f1", "parentFolderId": NSNull(), "name": "Money"],
                ], items: [
                    ProtonFixture.item("login", "Shop", content: [
                        "itemEmail": "me@example.com", "itemUsername": "shopper", "password": "p,\"ä\n",
                        "urls": ["https://shop.example/"], "totpUri": "otpauth://totp/Shop?secret=JBSWY3DPEHPK3PXP&period=60",
                        "autofillUrls": [["url": "https://shop.example/", "mode": 0], ["url": "https://pay.example/", "mode": 1],
                                         ["url": "https://old.example/", "mode": 2]],
                        "passkeys": [],
                    ], extraFields: [
                        ProtonFixture.field("Hint", "text", "blue"), ProtonFixture.field("Reset code", "hidden", "r-1"),
                        ["fieldName": "Second", "type": "totp", "data": ["totpUri": "otpauth://totp/B?secret=GEZDGNBV"]],
                        ["fieldName": "Since", "type": "timestamp", "data": ["timestamp": "2024-05-06"]],
                    ], extra: ["pinned": true, "folderId": "f2", "createTime": 1_600_000_000, "modifyTime": 1_700_000_000,
                               "files": ["bill.1a2b3c.pdf", "gone.99ff.txt"]]),
                    ProtonFixture.item("login", "Only mail", content: ["itemEmail": "me@example.com", "itemUsername": "", "password": "x"]),
                    ProtonFixture.item("note", "A note", note: "text"),
                    ProtonFixture.item("alias", "Newsletters", extra: ["aliasEmail": "news.123@alias.example"]),
                    ProtonFixture.item("creditCard", "Card", content: [
                        "cardholderName": "A. Person", "cardType": 2, "number": "4111", "verificationNumber": "987",
                        "expirationDate": "2030-01", "pin": "0000",
                    ]),
                    ProtonFixture.item("identity", "Me", content: [
                        "fullName": "A. Person", "socialSecurityNumber": "00-1", "gender": "",
                        "extraPersonalDetails": [ProtonFixture.field("Shoe size", "text", "42")],
                        "extraSections": [["sectionName": "Club", "sectionFields": [ProtonFixture.field("Member", "hidden", "77")]]],
                    ]),
                    ProtonFixture.item("sshKey", "Server", content: [
                        "privateKey": "-----BEGIN OPENSSH PRIVATE KEY-----\nAAAA\n-----END OPENSSH PRIVATE KEY-----",
                        "publicKey": "ssh-ed25519 AAAA me", "sections": [],
                    ]),
                    ProtonFixture.item("wifi", "Home net", content: ["ssid": "home", "password": "wifi-pw", "security": 3, "sections": []]),
                    ProtonFixture.item("custom", "License", content: [
                        "sections": [["sectionName": "App", "sectionFields": [ProtonFixture.field("Serial", "hidden", "S-1")]]],
                    ]),
                    ProtonFixture.item("hologram", "Future", content: ["beam": "on"]),
                    ProtonFixture.item("login", "Thrown away", content: ["itemUsername": "t", "password": "t"], extra: ["state": 2]),
                ]),
                "share2": ProtonFixture.vault("Empty", items: []),
            ]))
            .adding("Proton Pass/files/bill.1a2b3c.pdf", Data("PDF".utf8), deflated: true)
            .adding("Proton Pass/files/stray.abcd.txt", Data("?".utf8))

        let preview = try PasswordImportFile.preview(from: zip.data)

        XCTAssertEqual(preview.source, .protonPass)
        XCTAssertTrue(preview.skippedRows.isEmpty)
        XCTAssertEqual(preview.groups, [
            .init(path: ["Empty"]), .init(path: ["Personal"], notes: "Everyday things"),
            .init(path: ["Personal", "Money", "Banks"]), .init(path: ["Personal", "Money"]),
        ])

        let shop = try item("Shop", in: preview)
        XCTAssertEqual(shop.draft.username, "shopper")
        XCTAssertEqual(shop.draft.password, "p,\"ä\n")
        XCTAssertEqual(shop.draft.url, "https://shop.example/")
        XCTAssertEqual(shop.draft.customFields["Email"], "me@example.com")
        XCTAssertEqual(shop.draft.customFields["KP2A_URL_1"], "https://pay.example/")
        XCTAssertEqual(shop.draft.customFields["Never Fill On"], "https://old.example/")
        XCTAssertEqual(shop.draft.customFields["Hint"], "blue")
        XCTAssertEqual(shop.draft.customFields["Since"], "2024-05-06")
        XCTAssertEqual(shop.draft.customFields["Second"], "otpauth://totp/B?secret=GEZDGNBV")
        XCTAssertEqual(shop.draft.protectedCustomFieldKeys, ["Reset code", "Second"])
        XCTAssertEqual(shop.draft.totpConfig?.period, 60)
        XCTAssertEqual(shop.draft.tags, [FavoriteTag.name])
        XCTAssertEqual(shop.groupPath, ["Personal", "Money", "Banks"])
        XCTAssertEqual(shop.creationTime, Date(timeIntervalSince1970: 1_600_000_000))
        XCTAssertEqual(shop.modificationTime, Date(timeIntervalSince1970: 1_700_000_000))
        XCTAssertEqual(shop.draft.attachments, [.new(name: "bill.pdf", data: Data("PDF".utf8))])

        XCTAssertEqual(try item("Only mail", in: preview).draft.username, "me@example.com")
        XCTAssertNil(try item("Only mail", in: preview).draft.customFields["Email"])
        XCTAssertEqual(try item("A note", in: preview).draft.notes, "text")
        XCTAssertEqual(try item("Newsletters", in: preview).draft.username, "news.123@alias.example")

        let card = try item("Card", in: preview).draft
        XCTAssertEqual(card.customFields, ["Card Number": "4111", "Cardholder": "A. Person", "Expiration Date": "2030-01",
                                           "CVV": "987", "PIN": "0000", "Card Type": "Visa"])
        XCTAssertEqual(card.protectedCustomFieldKeys, ["Card Number", "CVV", "PIN"])

        let identity = try item("Me", in: preview).draft
        XCTAssertEqual(identity.customFields, ["Full Name": "A. Person", "Social Security Number": "00-1",
                                               "Shoe size": "42", "Club: Member": "77"])
        XCTAssertEqual(identity.protectedCustomFieldKeys, ["Social Security Number", "Club: Member"])

        let server = try item("Server", in: preview).draft
        XCTAssertEqual(server.attachments, [.new(name: "id_ed25519", data: Data("-----BEGIN OPENSSH PRIVATE KEY-----\nAAAA\n-----END OPENSSH PRIVATE KEY-----\n".utf8))])
        XCTAssertEqual(server.customFields, ["Public Key": "ssh-ed25519 AAAA me"])

        let wifi = try item("Home net", in: preview).draft
        XCTAssertEqual([wifi.username, wifi.password, wifi.customFields["Security"]], ["", "wifi-pw", "WPA3"])
        XCTAssertEqual(wifi.customFields["SSID"], "home")
        XCTAssertEqual(preview.items.compactMap(\.draft.entryType?.choice), ["secure-note", "credit-card", "identity", "ssh-key", "wifi"].map {
            .builtIn(id: "builtin:\($0)")
        })
        XCTAssertEqual(try item("License", in: preview).draft.customFields, ["App: Serial": "S-1"])
        XCTAssertEqual(try item("Future", in: preview).draft.customFields, ["Beam": "on"])
        XCTAssertEqual(try item("Future", in: preview).draft.protectedCustomFieldKeys, ["Beam"])
        XCTAssertEqual(preview.items.filter(\.isTrashed).map(\.draft.title), ["Thrown away"])

        XCTAssertEqual(names(.aliases, in: preview), ["Newsletters"])
        XCTAssertEqual(names(.filesMissing, in: preview), ["Shop: gone.txt"])
        XCTAssertEqual(names(.filesUnused, in: preview), ["Proton Pass/files/stray.abcd.txt"])
        XCTAssertEqual(names(.websiteRules, in: preview), ["Shop", "Shop"])
        XCTAssertEqual(names(.unknownItemTypes, in: preview), ["Future"])
        XCTAssertNotNil(names(.sharedVaultsMissing, in: preview))
    }

    func testProtonPassPasskeysSignInAsTheSameKeyAndFurtherOnesBecomeEntries() throws {
        let first = P256.Signing.PrivateKey()
        let second = Curve25519.Signing.PrivateKey()
        let withSecret = P256.Signing.PrivateKey()
        let json = try ProtonFixture.json(vaults: ["s": ProtonFixture.vault("V", items: [
            ProtonFixture.item("login", "Site", content: ["itemEmail": "me@example.com", "password": "", "urls": ["https://site.example"],
                "passkeys": [ProtonFixture.passkey(id: "one", content: ProtonFixture.content(p256: first)),
                             ProtonFixture.passkey(id: "two", content: ProtonFixture.content(ed25519: second)),
                             ProtonFixture.passkey(id: "three", content: ProtonFixture.content(p256: withSecret, extraSecret: true))]]),
            ProtonFixture.item("login", "Broken", content: ["password": "",
                "passkeys": [ProtonFixture.passkey(id: "x", content: Data([0xC1]))]]),
        ])])

        let preview = try PasswordImportFile.preview(from: json)

        let site = preview.items.filter { $0.draft.title == "Site" }
        XCTAssertEqual(site.count, 3)
        XCTAssertEqual(site.map { $0.draft.customFields[PasskeyCredential.privateKeyPEMKey] }, [
            PasskeySigningKey.es256(first).pemRepresentation, PasskeySigningKey.ed25519(second).pemRepresentation,
            PasskeySigningKey.es256(withSecret).pemRepresentation,
        ])
        XCTAssertEqual(site[0].draft.customFields[PasskeyCredential.credentialIDKey], base64URLEncode(Data("one".utf8)))
        XCTAssertEqual(site[0].draft.customFields[PasskeyCredential.relyingPartyKey], "site.example")
        XCTAssertEqual(site[0].draft.protectedCustomFieldKeys?.contains(PasskeyCredential.privateKeyPEMKey), true)
        XCTAssertEqual(site.map(\.groupPath), [["V"], ["V"], ["V"]])
        XCTAssertNil(site[0].draft.customFields["Passkey Data"])
        XCTAssertNotNil(site[2].draft.customFields["Passkey Data"])
        XCTAssertEqual(names(.additionalPasskeys, in: preview), ["Site", "Site"])
        XCTAssertEqual(names(.passkeysWithExtraData, in: preview), ["Site"])

        let broken = try item("Broken", in: preview).draft
        XCTAssertNil(broken.customFields[PasskeyCredential.credentialIDKey])
        XCTAssertEqual(broken.customFields["Passkey Data"], Data([0xC1]).base64EncodedString())
        XCTAssertEqual(broken.protectedCustomFieldKeys?.contains("Passkey Data"), true)
        XCTAssertEqual(names(.passkeysUnusable, in: preview), ["Broken"])
    }

    func testEncryptedProtonPassExportsSayWhichFormatToChoose() throws {
        let armored = Data("-----BEGIN PGP MESSAGE-----\n\nabc\n-----END PGP MESSAGE-----\n".utf8)
        for data in [armored, ZipFixture().adding("Proton Pass/data.pgp", armored).data, Data([0xC3, 0x2E, 0x04, 0x09, 0xFF, 0x80])] {
            XCTAssertThrowsError(try PasswordImportFile.preview(from: data)) {
                XCTAssertEqual($0 as? PasswordImportError, .encryptedProtonPass)
                XCTAssertTrue($0.localizedDescription.contains("ZIP"))
            }
        }
    }

    func testProtonPassCSVReadsCardsAndIdentitiesAndSaysWhatTheFormatLacks() throws {
        let csv = """
        type,name,url,autofillUrls,email,username,password,note,totp,createTime,modifyTime,vault
        login,Shop,"https://a.example, https://b.example",,me@example.com,,pw,"line 1
        line 2",otpauth://totp/x?secret=JBSWY3DP,1600000000,1700000000,Personal
        creditCard,Card,,,,,,"{""cardholderName"":""A"",""cardType"":0,""number"":""42"",""note"":""kept""}",,1,1,Work
        wifi,Net,,,,,,,,1,1,Work

        """
        let preview = try PasswordImportFile.preview(from: Data(csv.utf8))

        XCTAssertEqual(preview.source, .protonPassCSV)
        let shop = try item("Shop", in: preview)
        XCTAssertEqual(shop.row, 2)
        XCTAssertEqual([shop.draft.username, shop.draft.password, shop.draft.notes], ["me@example.com", "pw", "line 1\nline 2"])
        XCTAssertEqual(shop.draft.url, "https://a.example")
        XCTAssertEqual(shop.draft.customFields, ["KP2A_URL_1": "https://b.example"])
        XCTAssertNotNil(shop.draft.totpConfig)
        XCTAssertEqual(shop.groupPath, ["Personal"])
        let card = try item("Card", in: preview).draft
        XCTAssertEqual(card.notes, "kept")
        XCTAssertEqual(card.customFields, ["Card Number": "42", "Cardholder": "A"])
        XCTAssertNotNil(names(.incompleteProtonCSV, in: preview))
        XCTAssertEqual(names(.itemsWithoutContent, in: preview), ["Net"])
    }

    // MARK: - Bitwarden

    func testBitwardenZipBringsItemsFoldersAndFiles() throws {
        let key = P256.Signing.PrivateKey()
        let credentialID = UUID()
        let items: [[String: Any]] = [
            ["type": 1, "name": "Shop", "notes": "n", "favorite": true, "folderId": "f", "reprompt": 1, "id": "1",
             "creationDate": "2024-01-02T03:04:05.000Z", "revisionDate": "2024-02-03T04:05:06.000Z",
             "fields": [["name": "Hint", "value": "blue", "type": 0], ["name": "PIN", "value": "12", "type": 1],
                        ["name": "Same", "value": NSNull(), "type": 3, "linkedId": 100]],
             "passwordHistory": [["lastUsedDate": "2023-01-01T00:00:00.000Z", "password": "old"]],
             "login": ["username": "me", "password": "pw", "totp": "jbsw y3dp ehpk 3pxp",
                       "uris": [["uri": "https://shop.example", "match": NSNull()], ["uri": "androidapp://com.example", "match": NSNull()],
                                ["uri": "^https://x", "match": 4]],
                       "fido2Credentials": [["credentialId": credentialID.uuidString.lowercased(), "keyType": "public-key", "keyAlgorithm": "ECDSA",
                                             "keyCurve": "P-256", "keyValue": base64URLEncode(PasskeySigningKey.es256(key).derRepresentation),
                                             "rpId": "shop.example", "userHandle": base64URLEncode(Data("u".utf8)), "userName": "me", "counter": "0",
                                             "discoverable": "true"]]]],
            ["type": 1, "name": "Steam", "login": ["totp": "steam://JBSWY3DPEHPK3PXP"]],
            ["type": 2, "name": "Memo: a/b", "notes": "secret", "secureNote": ["type": 0]],
            ["type": 3, "name": "Card", "card": ["number": "42", "expMonth": "3", "expYear": "2030", "code": "1", "brand": "Visa"]],
            ["type": 4, "name": "Me", "identity": ["firstName": "A", "ssn": "1-2", "username": "person"]],
            ["type": 5, "name": "Key", "sshKey": ["privateKey": "-----BEGIN PRIVATE KEY-----\n", "publicKey": "ssh-rsa AAAA", "keyFingerprint": "SHA256:x"]],
            ["type": 6, "name": "Bank", "bankAccount": ["bankName": "B", "accountNumber": "123", "swiftCode": "SW"]],
            ["type": 1, "name": "Gone", "deletedDate": "2024-01-02T03:04:05.000Z", "login": ["username": "g"]],
        ]
        let json = try JSONSerialization.data(withJSONObject: [
            "encrypted": false, "folders": [["id": "f", "name": "Web/Shops"]], "items": items,
        ])
        let zip = ZipFixture().adding("data.json", json, deflated: true)
            .adding("attachments/Shop/a.txt", Data("a".utf8))
            .adding("attachments/Memo_ a_b/b.txt", Data("b".utf8))

        let preview = try PasswordImportFile.preview(from: zip.data)

        XCTAssertEqual(preview.source, .bitwarden)
        XCTAssertEqual(preview.groups, [.init(path: ["Web", "Shops"])])
        let shop = try item("Shop", in: preview)
        XCTAssertEqual(shop.groupPath, ["Web", "Shops"])
        XCTAssertEqual(shop.creationTime, ISO8601DateFormatter().date(from: "2024-01-02T03:04:05Z"))
        XCTAssertEqual(shop.draft.tags, [FavoriteTag.name])
        XCTAssertEqual(shop.draft.totpConfig?.secret, "JBSWY3DPEHPK3PXP")
        XCTAssertEqual(shop.draft.url, "https://shop.example")
        XCTAssertEqual(shop.draft.customFields["AndroidApp"], "com.example")
        XCTAssertEqual(shop.draft.customFields["Website Pattern"], "^https://x")
        XCTAssertEqual(shop.draft.customFields["Same"], "Linked to the username")
        XCTAssertEqual(shop.draft.customFields["Previous Passwords"], "2023-01-01T00:00:00.000Z  old")
        XCTAssertEqual(shop.draft.customFields[PasskeyCredential.privateKeyPEMKey], PasskeySigningKey.es256(key).pemRepresentation)
        XCTAssertEqual(shop.draft.customFields[PasskeyCredential.credentialIDKey],
                       base64URLEncode(withUnsafeBytes(of: credentialID.uuid) { Data($0) }))
        XCTAssertTrue(try XCTUnwrap(shop.draft.protectedCustomFieldKeys).isSuperset(of: ["PIN", "Previous Passwords"]))
        XCTAssertEqual(shop.draft.attachments, [.new(name: "a.txt", data: Data("a".utf8))])
        XCTAssertEqual(try item("Steam", in: preview).draft.totpConfig?.encoder, .steam)
        XCTAssertEqual(try item("Memo: a/b", in: preview).draft.attachments, [.new(name: "b.txt", data: Data("b".utf8))])
        XCTAssertEqual(try item("Card", in: preview).draft.customFields["Expiration Date"], "03/2030")
        XCTAssertEqual(try item("Me", in: preview).draft.protectedCustomFieldKeys, ["Social Security Number"])
        XCTAssertEqual(try item("Key", in: preview).draft.customFields["Fingerprint"], "SHA256:x")
        XCTAssertEqual(try item("Bank", in: preview).draft.customFields, ["Bank Name": "B", "Account Number": "123", "SWIFT / BIC": "SW"])
        XCTAssertEqual(preview.items.filter(\.isTrashed).map(\.draft.title), ["Gone"])
        XCTAssertEqual(names(.reprompt, in: preview), ["Shop"])
    }

    func testEncryptedBitwardenExportSaysWhichFormatToChoose() throws {
        for json in [#"{"encrypted":true,"passwordProtected":true,"salt":"x","data":"2.x"}"#, #"{"encrypted":true,"folders":[],"items":[]}"#] {
            XCTAssertThrowsError(try PasswordImportFile.preview(from: Data(json.utf8))) {
                XCTAssertEqual($0 as? PasswordImportError, .encryptedBitwarden)
            }
        }
    }

    // MARK: - 1Password

    func testOnePasswordExportBringsFieldsFilesAndStates() throws {
        func field(_ id: String, _ title: String, _ kind: String, _ value: Any) -> [String: Any] {
            ["id": id, "title": title, "value": [kind: value], "guarded": false, "inputTraits": ["keyboard": "default"]]
        }
        let login: [String: Any] = [
            "uuid": "a", "favIndex": 1, "createdAt": 1_600_000_000, "updatedAt": 1_700_000_000, "state": "active", "categoryUuid": "001",
            "overview": ["title": "Shop", "url": "https://shop.example", "tags": ["one", "two"], "ps": 90,
                         "urls": [["label": "website", "url": "https://shop.example"], ["label": "website", "url": "https://b.example"]]],
            "details": [
                "loginFields": [["value": "me", "designation": "username"], ["value": "pw", "designation": "password"],
                                ["value": "yes", "name": "remember", "fieldType": "T"]],
                "notesPlain": "n",
                "sections": [["title": "More", "name": "x", "fields": [
                    field("TOTP_1", "one-time password", "totp", "JBSWY3DPEHPK3PXP"),
                    field("f1", "secret", "concealed", "s"), field("f2", "since", "date", 1_451_649_660),
                    field("f3", "mail", "email", ["email_address": "me@example.com", "provider": NSNull()]),
                    field("f4", "see", "reference", "b"), field("f5", "scan", "file", ["fileName": "s.png", "documentId": "doc1"]),
                    field("f6", "home", "address", ["street": "1 Road", "city": "Town", "country": "us", "zip": "", "state": ""]),
                ]]],
                "passwordHistory": [["value": "old", "time": 1_500_000_000]],
            ],
        ]
        let card: [String: Any] = [
            "uuid": "b", "state": "archived", "categoryUuid": "002", "overview": ["title": "Card"],
            "details": ["sections": [["title": "", "fields": [field("ccnum", "number", "creditCardNumber", "42"),
                                                                field("expiry", "expiry date", "monthYear", 203_006)]]]],
        ]
        let json = try JSONSerialization.data(withJSONObject: ["accounts": [["attrs": ["accountName": "Me"], "vaults": [
            ["attrs": ["name": "Private", "desc": "d", "avatar": "face.png"], "items": [login, card]],
        ]]]])
        let zip = ZipFixture().adding("export.attributes", Data("{}".utf8)).adding("export.data", json, deflated: true)
            .adding("files/doc1__s.png", Data("png".utf8)).adding("files/face.png", Data("face".utf8))

        let preview = try PasswordImportFile.preview(from: zip.data)

        XCTAssertEqual(preview.source, .onePassword)
        XCTAssertEqual(preview.groups, [.init(path: ["Private"], notes: "d")])
        XCTAssertTrue(preview.notices.isEmpty, "\(preview.notices)")
        let shop = try item("Shop", in: preview).draft
        XCTAssertEqual([shop.username, shop.password, shop.url, shop.notes], ["me", "pw", "https://shop.example", "n"])
        XCTAssertEqual(Set(shop.tags), ["one", "two", FavoriteTag.name])
        XCTAssertNotNil(shop.totpConfig)
        XCTAssertEqual(shop.customFields, [
            "remember": "yes", "KP2A_URL_1": "https://b.example", "More: secret": "s", "More: since": "2016-01-01",
            "More: mail": "me@example.com", "More: see": "Card", "More: home": "1 Road\nTown\nus",
            "Previous Passwords": "2017-07-14  old",
        ])
        XCTAssertEqual(shop.protectedCustomFieldKeys, ["More: secret", "Previous Passwords"])
        XCTAssertEqual(shop.attachments, [.new(name: "s.png", data: Data("png".utf8))])
        let imported = try item("Card", in: preview).draft
        XCTAssertEqual(imported.customFields, ["Card Number": "42", "Expiration Date": "06/2030"])
        XCTAssertEqual(imported.tags, ["Archived"])
    }

    // MARK: - CSV

    func testAnyCSVIsMappedByColumnNameAndRemapped() throws {
        let csv = "url;username;password;totp;extra;name;grouping;fav;Recovery key\r\n"
            + "https://a.example;me;\"p;w\";;note;Shop;Web\\Shops;1;abc\r\n"
        var preview = try PasswordImportFile.preview(from: Data(csv.utf8))
        XCTAssertEqual(preview.source, .csv)
        var shop = try item("Shop", in: preview)
        XCTAssertEqual([shop.draft.username, shop.draft.password, shop.draft.url, shop.draft.notes], ["me", "p;w", "https://a.example", "note"])
        XCTAssertEqual(shop.groupPath, ["Web", "Shops"])
        XCTAssertEqual(shop.draft.tags, [FavoriteTag.name])
        XCTAssertEqual(shop.draft.customFields, ["Recovery key": "abc"])
        XCTAssertEqual(shop.draft.protectedCustomFieldKeys, ["Recovery key"])

        var table = try XCTUnwrap(preview.table)
        table.setRole(.ignored, forColumn: 8)
        table.setRole(.title, forColumn: 1)
        XCTAssertEqual(table.roles[5], .customField, "a column gives up a role another one takes")
        preview = try CSVTableImporter.preview(of: table)
        shop = try item("me", in: preview)
        XCTAssertEqual(shop.draft.customFields, ["name": "Shop"])
        XCTAssertEqual(names(.columnsIgnored, in: preview), ["Recovery key"])
    }

    func testCSVWithoutColumnNamesKeepsEveryValueUntilMapped() throws {
        let preview = try PasswordImportFile.preview(from: Data("Shop,me,pw\nOther,you,\n".utf8))
        let table = try XCTUnwrap(preview.table)
        XCTAssertFalse(table.hasHeaderRow)
        XCTAssertEqual(preview.items.count, 2)
        XCTAssertEqual(preview.items.first?.row, 1)
        XCTAssertEqual(preview.items.first?.draft.customFields.values.sorted(), ["Shop", "me", "pw"])
        XCTAssertEqual(preview.items.first?.draft.protectedCustomFieldKeys?.count, 3)
    }

    // MARK: - Rules for all formats

    func testReservedNamesPlaceholdersAndControlCharactersAreHandled() throws {
        let json = try ProtonFixture.json(vaults: ["s": ProtonFixture.vault("V", items: [
            ProtonFixture.item("custom", "Names", extraFields: [
                ProtonFixture.field("KPEX_PASSKEY_PRIVATE_KEY_PEM", "text", "a"), ProtonFixture.field("TimeOtp-Secret-Base32", "text", "b"),
                ProtonFixture.field("Password", "hidden", "c"), ProtonFixture.field("Note", "text", "d"), ProtonFixture.field("Note", "text", "e"),
                ProtonFixture.field("KP2A_URL_1", "text", "https://other.example"), ProtonFixture.field("", "text", "f"),
            ]),
            ProtonFixture.item("note", "Reference", note: "{REF:P@I:00000000000000000000000000000000}"),
            ProtonFixture.item("note", "Bell\u{7}", note: "a\u{1}b"),
        ])])
        let preview = try PasswordImportFile.preview(from: json)

        XCTAssertEqual(try item("Names", in: preview).draft.customFields, [
            "Imported KPEX_PASSKEY_PRIVATE_KEY_PEM": "a", "Imported TimeOtp-Secret-Base32": "b", "Imported Password": "c",
            "Note": "d", "Note 2": "e", "Imported KP2A_URL_1": "https://other.example", "Field": "f",
        ])
        XCTAssertEqual(preview.skippedRows, [.init(row: 2, reason: .fieldReference, title: "Reference")])
        XCTAssertEqual(try item("Bell", in: preview).draft.notes, "ab")
        XCTAssertEqual(names(.charactersRemoved, in: preview), ["Bell"])
    }

    func testOnlyEqualItemsOfAVaultExportRepeatEachOther() throws {
        func login(_ password: String) -> [String: Any] {
            ProtonFixture.item("login", "Shop", content: ["itemUsername": "me", "password": password, "urls": ["https://shop.example"]])
        }
        let preview = try PasswordImportFile.preview(from: ProtonFixture.json(vaults: [
            "s": ProtonFixture.vault("V", items: [login("1"), login("2"), login("1")]),
        ]))
        XCTAssertEqual(preview.likelyDuplicateRows(existing: []), [3])
        XCTAssertEqual(preview.likelyDuplicateRows(existing: [.init(title: "", username: "me", url: "https://shop.example")]), [1, 2, 3])
    }

    func testUnknownAndDamagedFilesAreRefused() {
        let cases: [(Data, PasswordImportError)] = [
            (Data("{\"a\":1}".utf8), .unknownFile), (Data("{\"vaults\":".utf8), .damagedFile),
            (Data("just text".utf8), .unknownFile), (ZipFixture().adding("x.txt", Data()).data, .unknownFile),
            (Data([0x50, 0x4B, 0x03, 0x04, 0x00]), .damagedFile), (Data([0x00, 0x01, 0x02]), .notUTF8Text),
        ]
        for (data, expected) in cases {
            XCTAssertThrowsError(try PasswordImportFile.preview(from: data)) {
                XCTAssertEqual($0 as? PasswordImportError, expected)
            }
        }
    }

    private func item(_ title: String, in preview: PasswordImportPreview) throws -> PasswordImportPreview.Item {
        try XCTUnwrap(preview.items.first { $0.draft.title == title }, title)
    }

    private func names(_ kind: PasswordImportNotice.Kind, in preview: PasswordImportPreview) -> [String]? {
        preview.notices.first { $0.kind == kind }?.names
    }
}

final class ZipArchiveReaderTests: XCTestCase {
    func testReadsStoredAndDeflatedFiles() throws {
        let long = Data(repeating: 65, count: 300_000)
        let archive = try ZipArchiveReader(ZipFixture().adding("folder/", Data()).adding("a", Data("one".utf8)).adding("b", long, deflated: true).data)
        XCTAssertEqual(archive.entries.map(\.name), ["a", "b"])
        XCTAssertEqual(try archive.contents(of: XCTUnwrap(archive.entry(named: "a"))), Data("one".utf8))
        XCTAssertEqual(try archive.contents(of: XCTUnwrap(archive.entry(named: "b"))), long)
    }

    func testRefusesABombByItsSizeBeforeInflating() throws {
        let zip = ZipFixture().adding("a", Data(repeating: 0, count: 60_000), deflated: true).adding("b", Data(repeating: 0, count: 60_000), deflated: true)
        XCTAssertThrowsError(try ZipArchiveReader(zip.data, maximumContentSize: 100_000)) {
            XCTAssertEqual($0 as? ZipArchiveReader.ReadError, .tooLarge)
        }
        // A size that understates or overstates what the data inflates to.
        for claimed in [10, 70_000, 200_000_000] {
            let archive = try ZipArchiveReader(ZipFixture().adding("a", Data(repeating: 0, count: 60_000), deflated: true, claimedSize: claimed).data)
            XCTAssertThrowsError(try archive.contents(of: archive.entries[0])) {
                XCTAssertEqual($0 as? ZipArchiveReader.ReadError, .damaged)
            }
        }
    }

    func testRefusesDamagedEncryptedAndAmbiguousArchives() throws {
        let good = ZipFixture().adding("name", Data("contents".utf8)).data
        for length in 4..<good.count {
            // Cut short anywhere, it must fail rather than trap.
            XCTAssertThrowsError(try ZipArchiveReader(good.prefix(length)))
        }
        var changed = good
        changed[34] ^= 1
        XCTAssertThrowsError(try { let archive = try ZipArchiveReader(changed); _ = try archive.contents(of: archive.entries[0]) }())
        for index in good.indices {
            var broken = good
            broken[index] = 0xFF
            if let archive = try? ZipArchiveReader(broken), let entry = archive.entries.first { _ = try? archive.contents(of: entry) }
        }
        XCTAssertThrowsError(try ZipArchiveReader(ZipFixture().adding("a", Data()).adding("a", Data()).data))
        let encrypted = try ZipArchiveReader(ZipFixture().adding("a", Data("x".utf8), flags: 1).data)
        XCTAssertThrowsError(try encrypted.contents(of: encrypted.entries[0])) {
            XCTAssertEqual($0 as? ZipArchiveReader.ReadError, .encrypted)
        }
    }
}

// MARK: - Fixtures

/// A ZIP archive built byte by byte.
struct ZipFixture {
    private var body = Data()
    private var directory = Data()
    private var count = 0

    func adding(_ name: String, _ contents: Data, deflated: Bool = false, claimedSize: Int? = nil, flags: Int = 0) -> ZipFixture {
        var next = self
        let stored = deflated ? ((try? (contents as NSData).compressed(using: .zlib) as Data) ?? Data()) : contents
        func number(_ value: Int, _ bytes: Int) -> Data { Data((0..<bytes).map { UInt8(truncatingIfNeeded: value >> ($0 * 8)) }) }
        let shared = number(flags, 2) + number(deflated ? 8 : 0, 2) + number(0, 4) + number(Int(ZipArchiveReader.crc32(contents)), 4)
            + number(stored.count, 4) + number(claimedSize ?? contents.count, 4) + number(name.utf8.count, 2) + number(0, 2)
        next.directory += number(0x0201_4B50, 4) + number(20, 2) + number(20, 2) + shared + number(0, 2) + number(0, 2) + number(0, 2)
            + number(0, 4) + number(body.count, 4) + Data(name.utf8)
        next.body += number(0x0403_4B50, 4) + number(20, 2) + shared + Data(name.utf8) + stored
        next.count += 1
        return next
    }

    var data: Data {
        func number(_ value: Int, _ bytes: Int) -> Data { Data((0..<bytes).map { UInt8(truncatingIfNeeded: value >> ($0 * 8)) }) }
        return body + directory + number(0x0605_4B50, 4) + number(0, 4) + number(count, 2) + number(count, 2)
            + number(directory.count, 4) + number(body.count, 4) + number(0, 2)
    }
}

enum ProtonFixture {
    static func json(vaults: [String: Any]) throws -> Data {
        try JSONSerialization.data(withJSONObject: ["version": "1.31.0", "userId": "u", "encrypted": false, "vaults": vaults])
    }

    static func vault(_ name: String, description: String = "", folders: [[String: Any]] = [], items: [[String: Any]]) -> [String: Any] {
        ["name": name, "description": description, "display": ["icon": 1, "color": 2], "folders": folders, "items": items]
    }

    static func item(_ type: String, _ name: String, note: String = "", content: [String: Any] = [:],
                     extraFields: [[String: Any]] = [], extra: [String: Any] = [:]) -> [String: Any] {
        ["itemId": UUID().uuidString, "shareId": "s", "folderId": NSNull(), "aliasEmail": NSNull(), "state": 1, "contentFormatVersion": 7,
         "createTime": 1_600_000_000, "modifyTime": 1_600_000_000, "pinned": false, "shareCount": 0, "files": [],
         "data": ["type": type, "metadata": ["name": name, "note": note, "itemUuid": "abcd"], "extraFields": extraFields,
                  "platformSpecific": ["android": ["allowedApps": []]], "content": content]]
            .merging(extra) { $1 }
    }

    static func field(_ name: String, _ type: String, _ value: String) -> [String: Any] {
        ["fieldName": name, "type": type, "data": ["content": value]]
    }

    static func passkey(id: String, content: Data) -> [String: Any] {
        ["keyId": id, "content": content.base64EncodedString(), "domain": "site.example", "rpId": "site.example", "rpName": "Site",
         "userName": "me", "userDisplayName": "me", "userId": "dQ==", "createTime": 1_700_000_000, "note": "",
         "credentialId": Data(id.utf8).base64EncodedString(), "userHandle": Data("u".utf8).base64EncodedString()]
    }

    static func content(p256 key: P256.Signing.PrivateKey, extraSecret: Bool = false) -> Data {
        content(kind: "EC2", curve: 1, x: key.publicKey.rawRepresentation.prefix(32), y: key.publicKey.rawRepresentation.suffix(32),
                secret: key.rawRepresentation, extraSecret: extraSecret)
    }

    static func content(ed25519 key: Curve25519.Signing.PrivateKey) -> Data {
        content(kind: "OKP", curve: 6, x: key.publicKey.rawRepresentation, y: nil, secret: key.rawRepresentation, extraSecret: false)
    }

    /// `{c: [bytes], v: 1}` around `{key: {kty, kid, par, …}, cid, …}`, numbers byte by byte as Proton packs them.
    private static func content(kind: String, curve: UInt8, x: Data, y: Data?, secret: Data, extraSecret: Bool) -> Data {
        func text(_ value: String) -> Data { Data([0xA0 | UInt8(value.utf8.count)]) + Data(value.utf8) }
        func bytes(_ value: Data) -> Data {
            Data([0xDC, UInt8(value.count >> 8), UInt8(value.count & 0xFF)]) + value.flatMap { $0 < 0x80 ? [$0] : [0xCC, $0] }
        }
        func map(_ pairs: [(String, Data)]) -> Data { pairs.reduce(Data([0x80 | UInt8(pairs.count)])) { $0 + text($1.0) + $1.1 } }
        func tagged(_ type: String, _ value: Data) -> Data { map([("t", text(type)), ("c", value)]) }
        func parameter(_ label: Int8, _ value: Data) -> Data {
            Data([0x92]) + tagged("int", Data([UInt8(bitPattern: label)])) + value
        }
        var parameters = [parameter(-1, tagged("int", map([("inner", bytes(Data([curve] + [UInt8](repeating: 0, count: 15))))]))),
                          parameter(-2, tagged("bytes", bytes(x)))]
        if let y { parameters.append(parameter(-3, tagged("bytes", bytes(y)))) }
        parameters.append(parameter(-4, tagged("bytes", bytes(secret))))
        let key = map([("kty", tagged("assign", text(kind))), ("par", parameters.reduce(Data([0x90 | UInt8(parameters.count)]), +))])
        let inner = map([("key", key), ("rid", text("site.example")), ("cnt", Data([0xC0]))]
            + (extraSecret ? [("ext", map([("hmac_secret", map([("cred_with_uv", bytes(Data([1, 2])))]))]))] : []))
        return map([("c", bytes(inner)), ("v", Data([1]))])
    }
}

/// `EntryEdit.importEntries` and the path from a preview into a session.
final class EntryImportBatchTests: XCTestCase {
    private let key = SymmetricKey(size: .bits256)

    private func makeDraft() -> (draft: DatabaseDraft, root: KPGroup, bin: KPGroup) {
        let bin = KPGroup(name: "Personal")
        let personal = KPGroup(name: "Personal", notes: "mine", entries: [KPEntry(title: "Old", password: .empty)])
        let root = KPGroup(name: "Root", groups: [bin, personal])
        let draft = DatabaseDraft(rootGroup: root, meta: KPMeta(recycleBin: .group(bin.id)), sessionKey: key,
                                  binaryPoolFields: [Data([1]) + Data("pool".utf8)])
        return (draft, root, bin)
    }

    func testEntriesGoIntoNamedGroupsWithTheirDatesAndFilesInOneEdit() throws {
        let (draft, root, bin) = makeDraft()
        let created = Date(timeIntervalSince1970: 1_600_000_000)
        let batch = EntryImportBatch(entries: [
            .init(draft: EntryDraftPayload(title: "In personal", password: "pw", attachments: [
                .new(name: "same", data: Data("pool".utf8)), .new(name: "new", data: Data("new".utf8)),
            ]), groupPath: ["Personal"], creationTime: created, modificationTime: .distantFuture),
            .init(draft: EntryDraftPayload(title: "Deep"), groupPath: ["Work", "Mail"]),
            .init(draft: EntryDraftPayload(title: "Top", attachments: [.new(name: "again", data: Data("new".utf8))])),
        ], groups: [.init(path: ["Work"], notes: "w"), .init(path: ["Empty"]), .init(path: ["Personal"], notes: "ignored")])
        let edit = EntryEdit.importEntries(parentGroupID: root.id, batch: batch)

        let result = try draft.apply(edit)

        XCTAssertEqual(result.pendingEdits, [edit], "one step to save, retry or discard")
        XCTAssertEqual(result.rootGroup.groups.map(\.name), ["Personal", "Personal", "Work", "Empty"])
        XCTAssertEqual(result.rootGroup.groups.first?.id, bin.id)
        XCTAssertEqual(result.rootGroup.groups.first?.entries.count, 0, "never into the recycle bin")
        let personal = result.rootGroup.groups[1]
        XCTAssertEqual(personal.notes, "mine")
        XCTAssertEqual(personal.entries.map(\.title), ["Old", "In personal"])
        let entry = personal.entries[1]
        XCTAssertEqual(entry.creationTime, created)
        XCTAssertLessThanOrEqual(try XCTUnwrap(entry.lastModificationTime), .now)
        XCTAssertEqual(try entry.password.decrypt(using: key), "pw")
        XCTAssertEqual(entry.attachments.map(\.ref), [0, 1], "bytes the database holds are reused")
        XCTAssertEqual(result.rootGroup.entries.first?.attachments.map(\.ref), [1])
        XCTAssertEqual(result.binaryPoolFields?.count, 2)
        let work = result.rootGroup.groups[2]
        XCTAssertEqual(work.notes, "w")
        XCTAssertEqual(work.groups.first?.entries.map(\.title), ["Deep"])
        XCTAssertEqual(draft.rootGroup.groups.count, 2, "the draft it was applied to is left alone")
    }

    func testThousandsOfEntriesAreAddedInOnePass() throws {
        let (draft, root, _) = makeDraft()
        let entries = (0..<6_000).map { index in
            EntryImportBatch.Entry(draft: EntryDraftPayload(title: "Item \(index)", username: "u", password: "p\(index)"), groupPath: ["Vault \(index % 7)"])
        }
        let start = ContinuousClock.now
        let result = try draft.apply(.importEntries(parentGroupID: root.id, batch: EntryImportBatch(entries: entries)))
        XCTAssertEqual(result.rootGroup.allEntries.count, 6_001)
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(10))
    }

    @MainActor
    func testAProtonExportReachesTheDatabaseInOneSaveWithTrashLeftOutUnlessChosen() async throws {
        let json = try ProtonFixture.json(vaults: ["s": ProtonFixture.vault("Personal", items: [
            ProtonFixture.item("login", "Shop", content: ["itemUsername": "me", "password": "pw"]),
            ProtonFixture.item("note", "Thrown away", extra: ["state": 2]),
        ])])
        for includesTrash in [false, true] {
            let root = KPGroup(name: "Root", entries: [KPEntry(title: "Old", password: .empty)])
            let session = try await TestDatabaseSupport.makeUnlockedSession(root: root, bundle: Bundle(for: Self.self))
            defer { session.lockRequest(force: true) }
            let model = PasswordImportViewModel(
                destinationGroupID: root.id,
                duplicateCandidates: { session.importDuplicateCandidates },
                importOperation: { try await session.importEntries($0, into: $1) },
                fileLoader: { _ in try PasswordImportFile.preview(from: json) }
            )
            await model.loadFile(at: URL(fileURLWithPath: "/export.json"))
            XCTAssertEqual(model.trashedItemCount, 1)
            model.includesTrashedItems = includesTrash
            await model.performImport()

            XCTAssertNil(model.errorMessage)
            XCTAssertEqual(model.summary?.outcome, .saved)
            XCTAssertEqual(model.summary?.importedCount, includesTrash ? 2 : 1)
            XCTAssertEqual(model.summary?.skippedCount, includesTrash ? 0 : 1)
            XCTAssertNil(model.preview)
            let stored = try XCTUnwrap(session.currentRootGroup)
            XCTAssertEqual(stored.groups.first { $0.name == "Personal" }?.entries.map(\.title), ["Shop"])
            XCTAssertEqual(stored.groups.first { $0.name == String(localized: "Trash") }?.groups.first?.entries.map(\.title),
                           includesTrash ? ["Thrown away"] : nil)
        }
    }

    @MainActor
    func testChangingAColumnReadsTheTableAgain() async throws {
        let model = PasswordImportViewModel(destinationGroupID: UUID(), duplicateCandidates: { [] }, importOperation: { _, _ in .saved },
            fileLoader: { _ in try PasswordImportFile.preview(from: Data("name,secret word\nShop,abc\n".utf8)) })
        await model.loadFile(at: URL(fileURLWithPath: "/x.csv"))
        await model.updateTable { $0.setRole(.password, forColumn: 1) }
        XCTAssertEqual(model.itemsToImport.map(\.draft.password), ["abc"])
        XCTAssertTrue(model.canImport)
        model.discardPreview()
        await model.updateTable { $0.setRole(.title, forColumn: 1) }
        XCTAssertNil(model.preview)
    }
}
