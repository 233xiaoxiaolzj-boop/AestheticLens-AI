from typing import List
from fastapi import APIRouter
from app.schemas.common import Envelope
from app.schemas.assets import FilterItem

router = APIRouter(prefix="/assets", tags=["📦 胶片滤镜与 3D LUT 资产 (Filter Assets)"])

# 14 套短视频热门 512x512 3D LUT 真实元数据 (以 static/luts/ 为单一事实来源 SSOT)
FILTERS_DB = [
    FilterItem(
        lut_id="lut_fuji_nc",
        name_zh="富士 NC",
        category="film",
        lut_url="/static/luts/lut_fuji_nc.png",
        thumbnail_url="/static/luts/lut_fuji_nc.png",
        md5="fa300295b0babdf367a9c472a2695859"
    ),
    FilterItem(
        lut_id="lut_fuji_cc",
        name_zh="富士 CC",
        category="fresh",
        lut_url="/static/luts/lut_fuji_cc.png",
        thumbnail_url="/static/luts/lut_fuji_cc.png",
        md5="070ce43fb646cd3a9d034db51cbdf1cd"
    ),
    FilterItem(
        lut_id="lut_ccd_cool",
        name_zh="CCD 冷白",
        category="retro",
        lut_url="/static/luts/lut_ccd_cool.png",
        thumbnail_url="/static/luts/lut_ccd_cool.png",
        md5="c5ff0ebcf46974f7e22e63baff22c03e"
    ),
    FilterItem(
        lut_id="lut_film_warm_01",
        name_zh="柯达暖阳",
        category="film",
        lut_url="/static/luts/lut_film_warm_01.png",
        thumbnail_url="/static/luts/lut_film_warm_01.png",
        md5="acabf97042475152f193b58b779a413c"
    ),
    FilterItem(
        lut_id="lut_ricoh_gr",
        name_zh="理光 GR",
        category="street",
        lut_url="/static/luts/lut_ricoh_gr.png",
        thumbnail_url="/static/luts/lut_ricoh_gr.png",
        md5="3b9847839df6625eef8e75bedd8934ab"
    ),
    FilterItem(
        lut_id="lut_blue_hour",
        name_zh="蓝调时刻",
        category="night",
        lut_url="/static/luts/lut_blue_hour.png",
        thumbnail_url="/static/luts/lut_blue_hour.png",
        md5="3019863b695ba5c4a7304c201cccbeb3"
    ),
    FilterItem(
        lut_id="lut_maillard",
        name_zh="美拉德焦糖",
        category="warm",
        lut_url="/static/luts/lut_maillard.png",
        thumbnail_url="/static/luts/lut_maillard.png",
        md5="2e08bce3e59aae72393c9e9bdf0cebe3"
    ),
    FilterItem(
        lut_id="lut_hk_neon",
        name_zh="王家卫港风",
        category="cinema",
        lut_url="/static/luts/lut_hk_neon.png",
        thumbnail_url="/static/luts/lut_hk_neon.png",
        md5="638f5602c016c98171b9834f70f8eca5"
    ),
    FilterItem(
        lut_id="lut_japanese_air",
        name_zh="日系空气",
        category="fresh",
        lut_url="/static/luts/lut_japanese_air.png",
        thumbnail_url="/static/luts/lut_japanese_air.png",
        md5="8a04a7b17118c977188ea5d63f72025b"
    ),
    FilterItem(
        lut_id="lut_cream_peach",
        name_zh="奶油蜜桃",
        category="portrait",
        lut_url="/static/luts/lut_cream_peach.png",
        thumbnail_url="/static/luts/lut_cream_peach.png",
        md5="e6e8b39f9b4a93f4918f16d95cab1962"
    ),
    FilterItem(
        lut_id="lut_forest_olive",
        name_zh="森系冷绿",
        category="nature",
        lut_url="/static/luts/lut_forest_olive.png",
        thumbnail_url="/static/luts/lut_forest_olive.png",
        md5="4cf8edf062f6c86fcd496f9ac1dd1d33"
    ),
    FilterItem(
        lut_id="lut_clean_bright_02",
        name_zh="鲜食通透",
        category="food",
        lut_url="/static/luts/lut_clean_bright_02.png",
        thumbnail_url="/static/luts/lut_clean_bright_02.png",
        md5="38d6a896995121174e552adfdd9ec5af"
    ),
    FilterItem(
        lut_id="lut_cyber_teal_orange_03",
        name_zh="电影青橙",
        category="cinema",
        lut_url="/static/luts/lut_cyber_teal_orange_03.png",
        thumbnail_url="/static/luts/lut_cyber_teal_orange_03.png",
        md5="77217d6a90ef44c1e0f157877c409f95"
    ),
    FilterItem(
        lut_id="lut_mono_contrast_04",
        name_zh="徕卡黑白",
        category="monochrome",
        lut_url="/static/luts/lut_mono_contrast_04.png",
        thumbnail_url="/static/luts/lut_mono_contrast_04.png",
        md5="5a66ffb9ee063a8c23db014f13f58ebe"
    )
]


@router.get(
    "/filters",
    response_model=Envelope[List[FilterItem]],
    summary="全量胶片滤镜与 3D LUT 资产清单同步",
    description="向 iPhone 手机端下发预置的 14 套热门胶片与短视频风格滤镜元数据，包含中英文名称、分类标签、云端 512x512 纹理下载链接与 MD5 校验和。",
    response_description="14 套热门胶片滤镜元数据清单"
)
def list_filters():
    return Envelope[List[FilterItem]](
        code=200,
        message="success",
        request_id="req_filters_list",
        data=FILTERS_DB
    )
