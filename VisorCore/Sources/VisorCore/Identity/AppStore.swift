public struct CatalogueApp: Equatable {
    public let name: String
    public let url: String
    public let manifest: String?
}

public struct Entitlement: Equatable {
    public let name: String
    public let packageName: String
    public let versionCode: Int64
    public let versionName: String
    public let downloadURL: String
    public let sha256: String
}

extension MetaGraph {
    public func fetchAppCatalogue(token: Token, serial: String, osVersion: String) throws -> [CatalogueApp] {
        let json = try post(token, "WearablesAppStoreCatalogQuery", "162073133818421355301019414873",
                            storeVariables(serial: serial, osVersion: osVersion))
        return storeEdges(json, "discovery_applications").compactMap { edge in
            guard let node = edge["node"], let name = node.networkText("display_name"),
                  let url = node.networkNonBlank("web_app_url") else { return nil }
            return CatalogueApp(name: name, url: url, manifest: node.networkNonBlank("signed_web_app_manifest"))
        }
    }

    public func grantEntitlement(token: Token, appID: String) throws -> String? {
        let json = try post(token, "GrantAppEntitlementMutation", "281359618216026307092023647224",
                            networkStrings([("app", appID)]))
        return json.networkPath("data", "xar_grant_app_entitlement", "entitlement")?.networkNonBlank("package_name")
    }

    public func fetchEntitlements(token: Token, serial: String, osVersion: String) throws -> [Entitlement] {
        let json = try post(token, "WearablesAppStoreEntitlementBinaryQuery", "31207897482983152130374864073",
                            storeVariables(serial: serial, osVersion: osVersion))
        return try storeEdges(json, "binary_entitlements").compactMap { edge in
            guard let node = edge["node"], let url = node.networkNonBlank("download_url"),
                  let packageName = node.networkNonBlank("package_name") else { return nil }
            let version = try node["version_code"].map(KxAccess.content).flatMap(kotlinxLong) ?? 0
            let separator = url.contains("?") ? "&" : "?"
            return Entitlement(name: node.networkText("name") ?? "", packageName: packageName, versionCode: version,
                               versionName: node.networkText("version_name") ?? "",
                               downloadURL: url + separator + "device_serial=" + serial,
                               sha256: node.networkText("expected_hash") ?? "")
        }
    }

    private func storeVariables(serial: String, osVersion: String) -> KJson {
        networkStrings([("osVersion", osVersion), ("serial", serial)])
    }

    private func storeEdges(_ json: KJson, _ connection: String) -> [KJson] {
        json.networkPath("data", "viewer", "user", connection)?["edges"]?.array ?? []
    }
}
