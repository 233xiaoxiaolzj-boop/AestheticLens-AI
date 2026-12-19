import Foundation
import SwiftUI

/// 单一事实来源 (SSOT) 滤镜预设定义，覆盖自然原画 + 14 套抖音/小红书热门胶片与风格化滤镜
public struct FilterPreset: Identifiable, Equatable, Hashable {
    public let id: String             // 对应云端 lut_id，如 "lut_fuji_nc"
    public let nameZh: String         // 展示名，如 "富士 NC"
    public let tag: String            // 简短风格标签
    public let resourceName: String?  // Bundle 内 PNG 资源文件名（不含 .png），原画为 nil
    public let defaultIntensity: Float
    public let defaultVignette: Float // 0.0 ~ 0.5 柔暗角强度
    public let defaultGrain: Float    // 0.0 ~ 0.15 胶片颗粒强度
    public let swatchColors: [Color]  // 滤镜条色标圆点渐变色
    public let aliases: [String]      // 兼容旧名字或云端返回的不同称呼
    
    public var isOriginal: Bool { resourceName == nil }
}

public enum FilterCatalog {
    public static let natural = FilterPreset(
        id: "natural",
        nameZh: "自然原画",
        tag: "原片",
        resourceName: nil,
        defaultIntensity: 0.0,
        defaultVignette: 0.0,
        defaultGrain: 0.0,
        swatchColors: [Color(white: 0.85), Color(white: 0.45)],
        aliases: ["自然原画", "原画", "natural", "lut_identity"]
    )
    
    public static let allPresets: [FilterPreset] = [
        natural,
        FilterPreset(
            id: "lut_fuji_nc",
            nameZh: "富士 NC",
            tag: "经典负片",
            resourceName: "lut_fuji_nc",
            defaultIntensity: 0.88,
            defaultVignette: 0.12,
            defaultGrain: 0.035,
            swatchColors: [Color(red: 0.85, green: 0.55, blue: 0.35), Color(red: 0.18, green: 0.38, blue: 0.36)],
            aliases: ["富士NC", "富士 NC", "经典负片", "Classic Negative"]
        ),
        FilterPreset(
            id: "lut_fuji_cc",
            nameZh: "富士 CC",
            tag: "清冷高级",
            resourceName: "lut_fuji_cc",
            defaultIntensity: 0.88,
            defaultVignette: 0.06,
            defaultGrain: 0.02,
            swatchColors: [Color(red: 0.65, green: 0.82, blue: 0.90), Color(red: 0.25, green: 0.42, blue: 0.54)],
            aliases: ["富士CC", "富士 CC", "经典正片", "清冷感", "Classic Chrome"]
        ),
        FilterPreset(
            id: "lut_ccd_cool",
            nameZh: "CCD 冷白",
            tag: "千禧复古",
            resourceName: "lut_ccd_cool",
            defaultIntensity: 0.90,
            defaultVignette: 0.14,
            defaultGrain: 0.055,
            swatchColors: [Color(red: 0.78, green: 0.86, blue: 0.98), Color(red: 0.38, green: 0.45, blue: 0.68)],
            aliases: ["CCD冷白", "CCD 冷白", "CCD", "千禧冷白"]
        ),
        FilterPreset(
            id: "lut_film_warm_01",
            nameZh: "柯达暖阳",
            tag: "黄金胶片",
            resourceName: "lut_film_warm_01",
            defaultIntensity: 0.85,
            defaultVignette: 0.10,
            defaultGrain: 0.03,
            swatchColors: [Color(red: 1.0, green: 0.78, blue: 0.40), Color(red: 0.72, green: 0.38, blue: 0.20)],
            aliases: ["柯达暖阳", "落日暖调", "落日暖调胶片", "落日余晖胶片", "暖调复古胶片", "Portra"]
        ),
        FilterPreset(
            id: "lut_ricoh_gr",
            nameZh: "理光 GR",
            tag: "街头纪实",
            resourceName: "lut_ricoh_gr",
            defaultIntensity: 0.88,
            defaultVignette: 0.22,
            defaultGrain: 0.045,
            swatchColors: [Color(red: 0.48, green: 0.54, blue: 0.58), Color(red: 0.14, green: 0.18, blue: 0.22)],
            aliases: ["理光GR", "理光 GR", "GR正片", "街拍"]
        ),
        FilterPreset(
            id: "lut_blue_hour",
            nameZh: "蓝调时刻",
            tag: "情绪夜景",
            resourceName: "lut_blue_hour",
            defaultIntensity: 0.88,
            defaultVignette: 0.18,
            defaultGrain: 0.03,
            swatchColors: [Color(red: 0.26, green: 0.48, blue: 0.88), Color(red: 0.08, green: 0.16, blue: 0.38)],
            aliases: ["蓝调时刻", "蓝调", "Blue Hour"]
        ),
        FilterPreset(
            id: "lut_maillard",
            nameZh: "美拉德焦糖",
            tag: "秋冬暖棕",
            resourceName: "lut_maillard",
            defaultIntensity: 0.86,
            defaultVignette: 0.15,
            defaultGrain: 0.03,
            swatchColors: [Color(red: 0.80, green: 0.58, blue: 0.38), Color(red: 0.38, green: 0.22, blue: 0.14)],
            aliases: ["美拉德焦糖", "美拉德", "焦糖暖棕"]
        ),
        FilterPreset(
            id: "lut_hk_neon",
            nameZh: "王家卫港风",
            tag: "复古霓虹",
            resourceName: "lut_hk_neon",
            defaultIntensity: 0.90,
            defaultVignette: 0.24,
            defaultGrain: 0.06,
            swatchColors: [Color(red: 0.88, green: 0.32, blue: 0.28), Color(red: 0.12, green: 0.36, blue: 0.26)],
            aliases: ["王家卫港风", "港风", "香港电影"]
        ),
        FilterPreset(
            id: "lut_japanese_air",
            nameZh: "日系空气",
            tag: "清透高调",
            resourceName: "lut_japanese_air",
            defaultIntensity: 0.85,
            defaultVignette: 0.0,
            defaultGrain: 0.015,
            swatchColors: [Color(red: 0.82, green: 0.93, blue: 0.98), Color(red: 0.56, green: 0.78, blue: 0.86)],
            aliases: ["日系空气", "日系清透", "空气感"]
        ),
        FilterPreset(
            id: "lut_cream_peach",
            nameZh: "奶油蜜桃",
            tag: "甜美人像",
            resourceName: "lut_cream_peach",
            defaultIntensity: 0.85,
            defaultVignette: 0.04,
            defaultGrain: 0.015,
            swatchColors: [Color(red: 1.0, green: 0.80, blue: 0.78), Color(red: 0.94, green: 0.60, blue: 0.64)],
            aliases: ["奶油蜜桃", "蜜桃粉", "甜美人像"]
        ),
        FilterPreset(
            id: "lut_forest_olive",
            nameZh: "森系冷绿",
            tag: "自然户外",
            resourceName: "lut_forest_olive",
            defaultIntensity: 0.88,
            defaultVignette: 0.12,
            defaultGrain: 0.025,
            swatchColors: [Color(red: 0.42, green: 0.62, blue: 0.48), Color(red: 0.14, green: 0.28, blue: 0.22)],
            aliases: ["森系冷绿", "冷绿", "森系"]
        ),
        FilterPreset(
            id: "lut_clean_bright_02",
            nameZh: "鲜食通透",
            tag: "美食静物",
            resourceName: "lut_clean_bright_02",
            defaultIntensity: 0.82,
            defaultVignette: 0.0,
            defaultGrain: 0.0,
            swatchColors: [Color(red: 1.0, green: 0.88, blue: 0.68), Color(red: 0.95, green: 0.54, blue: 0.34)],
            aliases: ["鲜食通透", "纯净清透", "清透质感人像", "美食"]
        ),
        FilterPreset(
            id: "lut_cyber_teal_orange_03",
            nameZh: "电影青橙",
            tag: "冷暖大片",
            resourceName: "lut_cyber_teal_orange_03",
            defaultIntensity: 0.85,
            defaultVignette: 0.16,
            defaultGrain: 0.03,
            swatchColors: [Color(red: 0.96, green: 0.55, blue: 0.24), Color(red: 0.10, green: 0.46, blue: 0.56)],
            aliases: ["电影青橙", "赛博青橙", "赛博青橙夜景", "赛博青橙电影感"]
        ),
        FilterPreset(
            id: "lut_mono_contrast_04",
            nameZh: "徕卡黑白",
            tag: "经典银盐",
            resourceName: "lut_mono_contrast_04",
            defaultIntensity: 0.95,
            defaultVignette: 0.20,
            defaultGrain: 0.05,
            swatchColors: [Color(white: 0.72), Color(white: 0.12)],
            aliases: ["徕卡黑白", "德味黑白", "德味高反差黑白", "黑白"]
        )
    ]
    
    /// 根据 lut_id 或中文别名精准解析为 FilterPreset
    public static func resolve(idOrName: String) -> FilterPreset {
        let key = idOrName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let exact = allPresets.first(where: { $0.id.lowercased() == key || $0.nameZh.lowercased() == key }) {
            return exact
        }
        if let byAlias = allPresets.first(where: { preset in
            preset.aliases.contains(where: { $0.lowercased() == key })
        }) {
            return byAlias
        }
        if let partial = allPresets.first(where: { preset in
            preset.aliases.contains(where: { key.contains($0.lowercased()) || $0.lowercased().contains(key) })
        }) {
            return partial
        }
        return natural
    }
}
