"""
AestheticLens-AI 512x512 专业色彩科学 3D LUT 纹理贴图生成器 (v3.0)
遵循规范: Metal MSL 64x64x64 3D LUT 着色规范 (8x8 切片排布, Tile 0..63 = B, X = R, Y = G)

核心色彩管线特点:
1. 真正连续平滑的胶片色调曲线 (Filmic S-Curve + Highlight Roll-off + Black Lift), 杜绝线性截断断层;
2. 向量化 RGB <-> HSV 分区调色 (HSL 精准色相窗口 + 肤色角保护), 人像不过黄发脏;
3. 阴影 / 中灰 / 高光三段平滑分离调色 (Split Toning), 覆盖抖音/小红书/富士/CCD/理光/电影 14 套爆款风格;
4. 同时同步输出至 iOS 客户端资源包与云端静态目录, 并计算真实 MD5 校验和。
"""

import hashlib
import os
import numpy as np
from PIL import Image

CODE_ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
CLIENT_LUT_DIR = os.path.join(CODE_ROOT, "client", "AestheticLens", "Resources", "luts")
STATIC_LUT_DIR = os.path.join(CODE_ROOT, "static", "luts")

os.makedirs(CLIENT_LUT_DIR, exist_ok=True)
os.makedirs(STATIC_LUT_DIR, exist_ok=True)

GRID_TILES = 8
TILE_SIZE = 64
IMAGE_SIZE = GRID_TILES * TILE_SIZE  # 512


# ==========================================
# 专业色彩科学基础算子 (全向量化, 无断层)
# ==========================================

def clip01(x: np.ndarray) -> np.ndarray:
    return np.clip(x, 0.0, 1.0)


def luminance(rgb: np.ndarray) -> np.ndarray:
    """Rec.709 感知亮度"""
    return 0.2126 * rgb[..., 0] + 0.7152 * rgb[..., 1] + 0.0722 * rgb[..., 2]


def filmic_curve(
    x: np.ndarray,
    contrast: float = 0.0,
    gamma: float = 1.0,
    black_lift: float = 0.0,
    white_point: float = 1.0,
    highlight_rolloff: float = 0.0,
) -> np.ndarray:
    """
    平滑胶片色调曲线:
    - contrast > 0: 柔和 S 曲线增强对比, < 0: 柔化对比
    - gamma < 1.0: 提亮中间调, > 1.0: 压沉中间调
    - black_lift: 胶片黑位抬升 (Faded Blacks)
    - highlight_rolloff: 高光柔顺压缩 (防止天空/高光死白)
    """
    y = clip01(x)
    if gamma != 1.0:
        y = np.power(np.maximum(y, 1e-6), gamma)
    if contrast != 0.0:
        # 一阶连续三次平滑 S 曲线: y - c * y * (1 - y) * (1 - 2y)
        y = y + contrast * y * (1.0 - y) * (2.0 * y - 1.0)
        y = clip01(y)
    if highlight_rolloff > 0.0:
        # 仅作用于 > 0.55 高光区间的平滑压制
        hi = np.clip((y - 0.55) / 0.45, 0.0, 1.0)
        y = y - highlight_rolloff * (hi * hi) * 0.12
    y = black_lift + (white_point - black_lift) * clip01(y)
    return clip01(y)


def apply_vibrance(rgb: np.ndarray, vibrance: float = 0.0, saturation: float = 1.0) -> np.ndarray:
    """自然饱和度 (优先保护高饱和与肤色区域) + 全局饱和度"""
    lum = luminance(rgb)[..., None]
    out = rgb.copy()
    if vibrance != 0.0:
        max_c = np.max(out, axis=-1, keepdims=True)
        min_c = np.min(out, axis=-1, keepdims=True)
        sat_est = max_c - min_c
        # 低饱和像素吃更多增益, 高饱和像素自然保护
        weight = 1.0 - sat_est
        out = lum + (out - lum) * (1.0 + vibrance * weight)
    if saturation != 1.0:
        lum2 = luminance(clip01(out))[..., None]
        out = lum2 + (out - lum2) * saturation
    return clip01(out)


def split_tone(
    rgb: np.ndarray,
    shadow_tint=(0.0, 0.0, 0.0),
    mid_tint=(0.0, 0.0, 0.0),
    highlight_tint=(0.0, 0.0, 0.0),
) -> np.ndarray:
    """阴影 / 中灰 / 高光三段平滑分离调色 (余弦贝尔权重, 绝无硬边色带)"""
    lum = luminance(rgb)[..., None]
    w_sh = np.power(1.0 - lum, 2.2)
    w_hi = np.power(lum, 2.2)
    w_mid = 4.0 * lum * (1.0 - lum)

    sh = np.array(shadow_tint, dtype=np.float32)[None, None, :]
    md = np.array(mid_tint, dtype=np.float32)[None, None, :]
    hi = np.array(highlight_tint, dtype=np.float32)[None, None, :]

    return clip01(rgb + w_sh * sh + w_mid * md + w_hi * hi)


def rgb_to_hsv(rgb: np.ndarray):
    r, g, b = rgb[..., 0], rgb[..., 1], rgb[..., 2]
    maxc = np.maximum(np.maximum(r, g), b)
    minc = np.minimum(np.minimum(r, g), b)
    v = maxc
    deltac = maxc - minc
    s = np.where(maxc > 1e-6, deltac / np.maximum(maxc, 1e-6), 0.0)

    rc = (maxc - r) / np.maximum(deltac, 1e-6)
    gc = (maxc - g) / np.maximum(deltac, 1e-6)
    bc = (maxc - b) / np.maximum(deltac, 1e-6)

    h = np.zeros_like(maxc)
    h = np.where((deltac > 1e-6) & (r == maxc), bc - gc, h)
    h = np.where((deltac > 1e-6) & (g == maxc), 2.0 + rc - bc, h)
    h = np.where((deltac > 1e-6) & (b == maxc), 4.0 + gc - rc, h)
    h = (h / 6.0) % 1.0
    return h, s, v


def hsv_to_rgb(h: np.ndarray, s: np.ndarray, v: np.ndarray) -> np.ndarray:
    h6 = (h % 1.0) * 6.0
    i = np.floor(h6).astype(np.int32)
    f = h6 - i
    p = v * (1.0 - s)
    q = v * (1.0 - s * f)
    t = v * (1.0 - s * (1.0 - f))
    i_mod = i % 6

    r = np.select([i_mod == 0, i_mod == 1, i_mod == 2, i_mod == 3, i_mod == 4, i_mod == 5], [v, q, p, p, t, v])
    g = np.select([i_mod == 0, i_mod == 1, i_mod == 2, i_mod == 3, i_mod == 4, i_mod == 5], [t, v, v, q, p, p])
    b = np.select([i_mod == 0, i_mod == 1, i_mod == 2, i_mod == 3, i_mod == 4, i_mod == 5], [p, p, t, v, v, q])
    return np.stack([r, g, b], axis=-1)


def hue_mask(h: np.ndarray, center_deg: float, width_deg: float) -> np.ndarray:
    """周期平滑高斯色相权重掩膜 (角度制 0..360)"""
    center = center_deg / 360.0
    width = width_deg / 360.0
    diff = np.abs(h - center)
    diff = np.minimum(diff, 1.0 - diff)
    return np.exp(-0.5 * (diff / width) ** 2)


def hsl_tweak(
    rgb: np.ndarray,
    center_deg: float,
    width_deg: float,
    hue_shift_deg: float = 0.0,
    sat_scale: float = 1.0,
    val_add: float = 0.0,
) -> np.ndarray:
    """对指定色相区间执行平滑 HSL 微调 (仅对有一定饱和度的彩色像素生效, 不污染中性灰/白)"""
    h, s, v = rgb_to_hsv(rgb)
    mask = hue_mask(h, center_deg, width_deg) * np.clip(s * 2.5, 0.0, 1.0)
    h_new = (h + (hue_shift_deg / 360.0) * mask) % 1.0
    s_new = np.clip(s * (1.0 + (sat_scale - 1.0) * mask), 0.0, 1.0)
    v_new = np.clip(v + val_add * mask, 0.0, 1.0)
    return clip01(hsv_to_rgb(h_new, s_new, v_new))


# ==========================================
# 15 套 3D LUT 风格变换 (1 恒等 + 14 爆款热门风格)
# ==========================================

def transform_identity(rgb: np.ndarray) -> np.ndarray:
    return rgb


def transform_fuji_nc(rgb: np.ndarray) -> np.ndarray:
    """1. 富士 NC (Classic Negative 经典负片): 高光微暖奶油、阴影透青绿、红橙深沉通透、复古立体"""
    out = rgb.copy()
    # 绿色微偏深青墨, 压低荧光绿; 橙色肤色去黄提白
    out = hsl_tweak(out, center_deg=110, width_deg=35, hue_shift_deg=+14, sat_scale=0.82, val_add=-0.04)
    out = hsl_tweak(out, center_deg=30, width_deg=22, hue_shift_deg=-4, sat_scale=0.92, val_add=+0.035)
    out = hsl_tweak(out, center_deg=5, width_deg=18, hue_shift_deg=+3, sat_scale=1.10, val_add=-0.02)
    out = hsl_tweak(out, center_deg=210, width_deg=32, hue_shift_deg=-6, sat_scale=0.90, val_add=-0.02)
    # 经典负片 S 曲线 + 轻抬黑位 + 高光压制
    out = filmic_curve(out, contrast=0.45, gamma=0.98, black_lift=0.022, white_point=0.98, highlight_rolloff=0.35)
    # 阴影青绿 + 高光暖奶油
    out = split_tone(out, shadow_tint=(-0.028, +0.014, +0.018), mid_tint=(+0.008, +0.002, -0.006), highlight_tint=(+0.028, +0.014, -0.018))
    out = apply_vibrance(out, vibrance=0.06, saturation=0.96)
    return out


def transform_fuji_cc(rgb: np.ndarray) -> np.ndarray:
    """2. 富士 CC (Classic Chrome 清冷感): 低饱和高通透、去黄提白、天空青蓝深邃克制"""
    out = rgb.copy()
    # 橙黄肤色去黄提亮, 蓝色更深邃清冷, 绿色克制低饱和
    out = hsl_tweak(out, center_deg=32, width_deg=24, hue_shift_deg=-5, sat_scale=0.84, val_add=+0.055)
    out = hsl_tweak(out, center_deg=58, width_deg=22, hue_shift_deg=-4, sat_scale=0.76, val_add=+0.02)
    out = hsl_tweak(out, center_deg=215, width_deg=35, hue_shift_deg=-5, sat_scale=1.14, val_add=-0.045)
    out = hsl_tweak(out, center_deg=120, width_deg=32, hue_shift_deg=+10, sat_scale=0.78, val_add=-0.02)
    out = filmic_curve(out, contrast=0.22, gamma=0.95, black_lift=0.015, white_point=0.99, highlight_rolloff=0.45)
    # 冷青调白平衡偏移 (R-, B+)
    out = split_tone(out, shadow_tint=(-0.020, +0.005, +0.032), mid_tint=(-0.014, +0.002, +0.020), highlight_tint=(-0.008, +0.002, +0.012))
    out = apply_vibrance(out, vibrance=0.04, saturation=0.86)
    return out


def transform_ccd_cool(rgb: np.ndarray) -> np.ndarray:
    """3. CCD 冷白 (Dazz 千禧复古数码): 冷青微粉、高光柔和泛白、去黄显白冷白皮直出"""
    out = rgb.copy()
    # 强烈去黄提白肤色, 蓝紫调突出
    out = hsl_tweak(out, center_deg=35, width_deg=26, hue_shift_deg=-8, sat_scale=0.80, val_add=+0.065)
    out = hsl_tweak(out, center_deg=60, width_deg=20, hue_shift_deg=-6, sat_scale=0.74, val_add=+0.03)
    out = hsl_tweak(out, center_deg=210, width_deg=35, hue_shift_deg=+4, sat_scale=1.12, val_add=+0.01)
    out = filmic_curve(out, contrast=0.18, gamma=0.92, black_lift=0.028, white_point=1.0, highlight_rolloff=0.15)
    # 暗部微紫蓝, 中间清冷青白, 高光泛淡冷白
    out = split_tone(out, shadow_tint=(-0.010, +0.002, +0.042), mid_tint=(-0.018, +0.004, +0.026), highlight_tint=(+0.006, +0.006, +0.020))
    out = apply_vibrance(out, vibrance=0.05, saturation=0.90)
    return out


def transform_kodak_portra(rgb: np.ndarray) -> np.ndarray:
    """4. 柯达暖阳 (Kodak Portra 400 / 兼容 lut_film_warm_01): 柔顺暖金、通透健康肤色、日落胶片"""
    out = rgb.copy()
    # 肤色温暖但绝不发蜡黄, 绿叶偏柔暖橄榄
    out = hsl_tweak(out, center_deg=30, width_deg=24, hue_shift_deg=-3, sat_scale=0.95, val_add=+0.04)
    out = hsl_tweak(out, center_deg=55, width_deg=22, hue_shift_deg=-8, sat_scale=0.92, val_add=+0.01)
    out = hsl_tweak(out, center_deg=115, width_deg=32, hue_shift_deg=-10, sat_scale=0.84, val_add=-0.01)
    out = filmic_curve(out, contrast=0.25, gamma=0.96, black_lift=0.024, white_point=0.985, highlight_rolloff=0.40)
    out = split_tone(out, shadow_tint=(+0.010, +0.004, +0.014), mid_tint=(+0.024, +0.010, -0.016), highlight_tint=(+0.042, +0.022, -0.024))
    out = apply_vibrance(out, vibrance=0.12, saturation=0.96)
    return out


def transform_ricoh_gr(rgb: np.ndarray) -> np.ndarray:
    """5. 理光 GR (Positive Film 街拍正片): 扎实暗部、利落反差、克制冷灰高级纪实感"""
    out = rgb.copy()
    out = hsl_tweak(out, center_deg=210, width_deg=35, hue_shift_deg=-8, sat_scale=1.08, val_add=-0.05)
    out = hsl_tweak(out, center_deg=120, width_deg=35, hue_shift_deg=+12, sat_scale=0.76, val_add=-0.04)
    out = hsl_tweak(out, center_deg=30, width_deg=22, hue_shift_deg=-2, sat_scale=0.90, val_add=+0.02)
    out = filmic_curve(out, contrast=0.58, gamma=1.04, black_lift=0.008, white_point=0.99, highlight_rolloff=0.30)
    out = split_tone(out, shadow_tint=(-0.016, -0.002, +0.014), mid_tint=(-0.004, +0.002, +0.004), highlight_tint=(+0.014, +0.010, -0.004))
    out = apply_vibrance(out, vibrance=0.04, saturation=0.88)
    return out


def transform_blue_hour(rgb: np.ndarray) -> np.ndarray:
    """6. 蓝调时刻 (Blue Hour 情绪夜景): 深邃幽蓝暗部与中灰, 保留纯净暖金高光灯光"""
    out = rgb.copy()
    # 强化蓝青深邃度, 暖色灯光向柔和琥珀微调
    out = hsl_tweak(out, center_deg=215, width_deg=40, hue_shift_deg=+4, sat_scale=1.22, val_add=-0.03)
    out = hsl_tweak(out, center_deg=35, width_deg=25, hue_shift_deg=-4, sat_scale=1.05, val_add=+0.03)
    out = filmic_curve(out, contrast=0.38, gamma=1.03, black_lift=0.016, white_point=0.99, highlight_rolloff=0.35)
    out = split_tone(out, shadow_tint=(-0.045, +0.005, +0.075), mid_tint=(-0.032, +0.004, +0.048), highlight_tint=(+0.025, +0.012, -0.005))
    out = apply_vibrance(out, vibrance=0.10, saturation=0.95)
    return out


def transform_maillard(rgb: np.ndarray) -> np.ndarray:
    """7. 美拉德焦糖 (秋冬暖棕美学): 压低荧光绿/亮蓝, 焦糖奶茶暖棕统一层次"""
    out = rgb.copy()
    # 把亮黄/橙聚拢为高级焦糖暖棕, 压低蓝绿荧光感
    out = hsl_tweak(out, center_deg=55, width_deg=26, hue_shift_deg=-16, sat_scale=0.85, val_add=-0.02)
    out = hsl_tweak(out, center_deg=28, width_deg=22, hue_shift_deg=-4, sat_scale=0.95, val_add=+0.01)
    out = hsl_tweak(out, center_deg=115, width_deg=38, hue_shift_deg=-20, sat_scale=0.58, val_add=-0.04)
    out = hsl_tweak(out, center_deg=210, width_deg=38, hue_shift_deg=-8, sat_scale=0.62, val_add=-0.04)
    out = filmic_curve(out, contrast=0.34, gamma=1.02, black_lift=0.026, white_point=0.965, highlight_rolloff=0.35)
    out = split_tone(out, shadow_tint=(+0.026, +0.006, -0.014), mid_tint=(+0.030, +0.012, -0.024), highlight_tint=(+0.034, +0.020, -0.018))
    out = apply_vibrance(out, vibrance=0.02, saturation=0.88)
    return out


def transform_hk_neon(rgb: np.ndarray) -> np.ndarray:
    """8. 王家卫港风 (90s HK Film): 墨绿暗部、暖琥珀高光、浓郁红唇霓虹、胶片复古反差"""
    out = rgb.copy()
    out = hsl_tweak(out, center_deg=5, width_deg=20, hue_shift_deg=-2, sat_scale=1.20, val_add=-0.01)
    out = hsl_tweak(out, center_deg=140, width_deg=40, hue_shift_deg=+10, sat_scale=1.10, val_add=-0.04)
    out = hsl_tweak(out, center_deg=45, width_deg=24, hue_shift_deg=-6, sat_scale=1.08, val_add=+0.01)
    out = filmic_curve(out, contrast=0.50, gamma=1.02, black_lift=0.028, white_point=0.97, highlight_rolloff=0.30)
    # 标志性港片暗部墨绿 + 高光暖黄
    out = split_tone(out, shadow_tint=(-0.036, +0.030, +0.012), mid_tint=(-0.006, +0.010, -0.010), highlight_tint=(+0.044, +0.026, -0.030))
    out = apply_vibrance(out, vibrance=0.08, saturation=0.98)
    return out


def transform_japanese_air(rgb: np.ndarray) -> np.ndarray:
    """9. 日系空气 (清透高调): 柔和提亮、低反差奶油空气感、淡青蓝通透影调"""
    out = rgb.copy()
    out = hsl_tweak(out, center_deg=32, width_deg=25, hue_shift_deg=-4, sat_scale=0.86, val_add=+0.055)
    out = hsl_tweak(out, center_deg=110, width_deg=35, hue_shift_deg=+12, sat_scale=0.82, val_add=+0.03)
    out = hsl_tweak(out, center_deg=205, width_deg=35, hue_shift_deg=-4, sat_scale=1.06, val_add=+0.02)
    out = filmic_curve(out, contrast=-0.12, gamma=0.88, black_lift=0.035, white_point=0.995, highlight_rolloff=0.25)
    out = split_tone(out, shadow_tint=(-0.012, +0.014, +0.032), mid_tint=(-0.008, +0.008, +0.018), highlight_tint=(+0.006, +0.010, +0.012))
    out = apply_vibrance(out, vibrance=0.04, saturation=0.88)
    return out


def transform_cream_peach(rgb: np.ndarray) -> np.ndarray:
    """10. 奶油蜜桃 (甜美氛围人像): 肤色白里透粉、去暗黄、高光柔嫩奶油质感"""
    out = rgb.copy()
    # 橙红肤色向蜜桃微粉移, 提亮去黄
    out = hsl_tweak(out, center_deg=28, width_deg=24, hue_shift_deg=-9, sat_scale=0.92, val_add=+0.065)
    out = hsl_tweak(out, center_deg=55, width_deg=22, hue_shift_deg=-10, sat_scale=0.80, val_add=+0.03)
    out = hsl_tweak(out, center_deg=350, width_deg=20, hue_shift_deg=+4, sat_scale=1.10, val_add=+0.02)
    out = filmic_curve(out, contrast=0.06, gamma=0.91, black_lift=0.030, white_point=0.995, highlight_rolloff=0.22)
    out = split_tone(out, shadow_tint=(+0.016, +0.004, +0.018), mid_tint=(+0.022, +0.006, +0.008), highlight_tint=(+0.028, +0.016, +0.008))
    out = apply_vibrance(out, vibrance=0.08, saturation=0.94)
    return out


def transform_forest_olive(rgb: np.ndarray) -> np.ndarray:
    """11. 森系冷绿 (户外草地/露营/公园): 去除刺眼荧光黄绿, 呈现高级冷润松针墨绿"""
    out = rgb.copy()
    # 把刺眼黄绿转向深邃冷翠绿, 保护肤色
    out = hsl_tweak(out, center_deg=78, width_deg=28, hue_shift_deg=+28, sat_scale=0.72, val_add=-0.04)
    out = hsl_tweak(out, center_deg=125, width_deg=35, hue_shift_deg=+18, sat_scale=0.86, val_add=-0.05)
    out = hsl_tweak(out, center_deg=30, width_deg=22, hue_shift_deg=-4, sat_scale=0.88, val_add=+0.04)
    out = filmic_curve(out, contrast=0.30, gamma=0.97, black_lift=0.020, white_point=0.985, highlight_rolloff=0.35)
    out = split_tone(out, shadow_tint=(-0.024, +0.016, +0.014), mid_tint=(-0.010, +0.008, +0.004), highlight_tint=(+0.010, +0.012, -0.004))
    out = apply_vibrance(out, vibrance=0.05, saturation=0.90)
    return out


def transform_food_vivid(rgb: np.ndarray) -> np.ndarray:
    """12. 鲜食通透 (探店美食/兼容 lut_clean_bright_02): 暖食诱人鲜亮, 白色餐具保持纯净不偏黄"""
    out = rgb.copy()
    # 精准提升红/橙/黄食物明度与色泽, 不染白盘
    out = hsl_tweak(out, center_deg=15, width_deg=24, hue_shift_deg=+2, sat_scale=1.18, val_add=+0.025)
    out = hsl_tweak(out, center_deg=45, width_deg=22, hue_shift_deg=-4, sat_scale=1.14, val_add=+0.02)
    out = hsl_tweak(out, center_deg=115, width_deg=30, hue_shift_deg=+4, sat_scale=1.10, val_add=+0.01)
    out = filmic_curve(out, contrast=0.28, gamma=0.94, black_lift=0.008, white_point=1.0, highlight_rolloff=0.25)
    out = split_tone(out, shadow_tint=(+0.004, +0.002, +0.006), mid_tint=(+0.008, +0.004, -0.004), highlight_tint=(+0.006, +0.004, -0.002))
    out = apply_vibrance(out, vibrance=0.20, saturation=1.04)
    return out


def transform_cinematic_teal(rgb: np.ndarray) -> np.ndarray:
    """13. 电影青橙 (克制级 Teal & Orange / 兼容 lut_cyber_teal_orange_03): 平滑冷暖分离 + 肤色锁定保护"""
    out = rgb.copy()
    # 把蓝青统一为电影青蓝, 保护橙色肤色不爆红
    out = hsl_tweak(out, center_deg=205, width_deg=38, hue_shift_deg=-10, sat_scale=1.14, val_add=-0.03)
    out = hsl_tweak(out, center_deg=115, width_deg=32, hue_shift_deg=+22, sat_scale=0.72, val_add=-0.03)
    out = hsl_tweak(out, center_deg=28, width_deg=22, hue_shift_deg=-2, sat_scale=1.04, val_add=+0.025)
    out = filmic_curve(out, contrast=0.44, gamma=1.00, black_lift=0.018, white_point=0.985, highlight_rolloff=0.38)
    out = split_tone(out, shadow_tint=(-0.044, +0.018, +0.046), mid_tint=(-0.008, +0.004, +0.008), highlight_tint=(+0.044, +0.018, -0.032))
    out = apply_vibrance(out, vibrance=0.10, saturation=0.96)
    return out


def transform_leica_mono(rgb: np.ndarray) -> np.ndarray:
    """14. 徕卡黑白 (Acros / Monochrom / 兼容 lut_mono_contrast_04): 胶片全色响应, 提亮肤色压暗天空, 灰阶细腻"""
    # 红黄滤镜黑白通道混合: 肤色红润通透, 蓝天更有层次
    lum = clip01(0.36 * rgb[..., 0] + 0.52 * rgb[..., 1] + 0.12 * rgb[..., 2])
    mono = filmic_curve(lum, contrast=0.62, gamma=1.00, black_lift=0.015, white_point=0.99, highlight_rolloff=0.25)
    # 极淡的经典银盐微暖底色 (防止死板数码灰)
    r = clip01(mono + 0.006 * mono * (1.0 - mono))
    g = clip01(mono + 0.003 * mono * (1.0 - mono))
    b = clip01(mono - 0.004 * mono * (1.0 - mono))
    return np.stack([r, g, b], axis=-1)


# (filename, lut_id, name_zh, category, transform_func)
LUT_CONFIGS = [
    ("lut_identity.png", "lut_identity", "自然原画", "natural", transform_identity),
    ("lut_fuji_nc.png", "lut_fuji_nc", "富士 NC", "film", transform_fuji_nc),
    ("lut_fuji_cc.png", "lut_fuji_cc", "富士 CC", "fresh", transform_fuji_cc),
    ("lut_ccd_cool.png", "lut_ccd_cool", "CCD 冷白", "retro", transform_ccd_cool),
    ("lut_film_warm_01.png", "lut_film_warm_01", "柯达暖阳", "film", transform_kodak_portra),
    ("lut_ricoh_gr.png", "lut_ricoh_gr", "理光 GR", "street", transform_ricoh_gr),
    ("lut_blue_hour.png", "lut_blue_hour", "蓝调时刻", "night", transform_blue_hour),
    ("lut_maillard.png", "lut_maillard", "美拉德焦糖", "warm", transform_maillard),
    ("lut_hk_neon.png", "lut_hk_neon", "王家卫港风", "cinema", transform_hk_neon),
    ("lut_japanese_air.png", "lut_japanese_air", "日系空气", "fresh", transform_japanese_air),
    ("lut_cream_peach.png", "lut_cream_peach", "奶油蜜桃", "portrait", transform_cream_peach),
    ("lut_forest_olive.png", "lut_forest_olive", "森系冷绿", "nature", transform_forest_olive),
    ("lut_clean_bright_02.png", "lut_clean_bright_02", "鲜食通透", "food", transform_food_vivid),
    ("lut_cyber_teal_orange_03.png", "lut_cyber_teal_orange_03", "电影青橙", "cinema", transform_cinematic_teal),
    ("lut_mono_contrast_04.png", "lut_mono_contrast_04", "徕卡黑白", "monochrome", transform_leica_mono),
]


def build_base_identity_grid() -> np.ndarray:
    """构建 512x512x3 的浮点基准 3D LUT 网格 (范围 0.0..1.0)"""
    grid = np.zeros((IMAGE_SIZE, IMAGE_SIZE, 3), dtype=np.float32)
    r_lin = np.linspace(0.0, 1.0, TILE_SIZE, dtype=np.float32)
    g_lin = np.linspace(0.0, 1.0, TILE_SIZE, dtype=np.float32)
    rr, gg = np.meshgrid(r_lin, g_lin)  # shape (64, 64)

    for tile_idx in range(64):
        tx = tile_idx % GRID_TILES
        ty = tile_idx // GRID_TILES
        bx = tx * TILE_SIZE
        by = ty * TILE_SIZE
        b_val = tile_idx / 63.0

        grid[by:by + TILE_SIZE, bx:bx + TILE_SIZE, 0] = rr
        grid[by:by + TILE_SIZE, bx:bx + TILE_SIZE, 1] = gg
        grid[by:by + TILE_SIZE, bx:bx + TILE_SIZE, 2] = b_val
    return grid


def generate_all() -> dict:
    base_grid = build_base_identity_grid()
    md5_map = {}

    for filename, lut_id, name_zh, category, func in LUT_CONFIGS:
        transformed = clip01(func(base_grid))
        img_u8 = np.clip(np.round(transformed * 255.0), 0, 255).astype(np.uint8)
        pil_img = Image.fromarray(img_u8, mode="RGB")

        client_path = os.path.join(CLIENT_LUT_DIR, filename)
        static_path = os.path.join(STATIC_LUT_DIR, filename)
        pil_img.save(client_path, "PNG", optimize=True)
        pil_img.save(static_path, "PNG", optimize=True)

        with open(static_path, "rb") as f:
            digest = hashlib.md5(f.read()).hexdigest()
        md5_map[lut_id] = digest
        size_kb = os.path.getsize(static_path) / 1024.0
        print(f"[OK] {filename:<28} | {name_zh:<8} | {size_kb:5.1f} KB | md5={digest}")

    return md5_map


if __name__ == "__main__":
    print("Generating 15 professional 512x512 3D LUT textures...")
    generate_all()
    print("All 3D LUT textures synced to client Resources/luts and cloud static/luts.")
