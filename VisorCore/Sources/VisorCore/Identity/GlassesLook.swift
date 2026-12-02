public struct GlassesLook: Equatable {
    public let style: String?
    public let styleName: String?
    public let color: String?
    public let colorName: String?
    public let lens: String?
    public let lensName: String?
    public let size: String?
}

public struct PairPicture: Equatable {
    public let light: String
    public let dark: String?
}

extension MetaGraph {
    public func fetchGlassesLook(token: Token, serial: String, locale: String = "en_US") throws -> GlassesLook? {
        let json = try post(token, "WearableDeviceSKUBySerialNumber", "42027378965141777947317603455",
                            networkStrings([("serial_number", serial)]), locale: locale)
        let edges = json.networkPath("data", "xar_ar_ent_wearable_device_sku_query_by_serial_number")?["edges"]?.array
        guard let node = edges?.first?.networkPath("node") else { return nil }
        let style = node["frame_style_new"]
        let color = node["frame_color_new"]
        let lens = node["lens_color_new"]
        return GlassesLook(style: style?.networkNonBlank("frame_style"), styleName: style?.networkNonBlank("frame_style_display_name"),
                           color: color?.networkNonBlank("frame_color"), colorName: color?.networkNonBlank("frame_color_display_name"),
                           lens: lens?.networkNonBlank("lens_color"), lensName: lens?.networkNonBlank("lens_color_display_name"),
                           size: node.networkNonBlank("device_size"))
    }

    public func fetchPairPictures(token: Token, serials: [String]) throws -> KMap<PairPicture> {
        let json = try post(token, "WearableDeviceAssetsBySerialNumbers", "256686669512680180239290821066",
                            networkObject([("serial_numbers", .array(serials.map(KJson.string)))]), locale: nil)
        let categories = json.networkPath("data", "xar_wearable_device_assets_by_serial_numbers")?["data"]?.array ?? []
        let images = categories.first { entry in
            entry.networkNumber("asset_category") == 2
        }
        var pictures = KMap<PairPicture>()
        for entry in images?["serial_specific"]?.array ?? [] {
            guard let serial = entry.networkNonBlank("serial_number"),
                  let picture = image(entry, "sku_specific") ?? image(entry, "device_specific") else { continue }
            pictures[serial] = picture
        }
        return pictures
    }

    private func image(_ entry: KJson, _ group: String) -> PairPicture? {
        for asset in entry[group]?["assets"]?.array ?? [] {
            guard let url = asset.networkNonBlank("asset_manager_url"),
                  asset.networkNonBlank("asset_type") == "IMAGE", asset.networkNonBlank("status") == "ACTIVE" else { continue }
            return PairPicture(light: url, dark: asset.networkNonBlank("asset_manager_url_dark"))
        }
        return nil
    }
}
