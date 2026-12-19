def test_list_filters(client):
    response = client.get("/api/v1/assets/filters")
    assert response.status_code == 200
    res_json = response.json()
    assert res_json["code"] == 200
    assert len(res_json["data"]) == 14
    lut_ids = [item["lut_id"] for item in res_json["data"]]
    # 验证新增爆款滤镜与历史兼容 ID 均在线
    for expected in [
        "lut_fuji_nc",
        "lut_fuji_cc",
        "lut_ccd_cool",
        "lut_ricoh_gr",
        "lut_blue_hour",
        "lut_maillard",
        "lut_hk_neon",
        "lut_japanese_air",
        "lut_cream_peach",
        "lut_forest_olive",
        "lut_film_warm_01",
        "lut_clean_bright_02",
        "lut_cyber_teal_orange_03",
        "lut_mono_contrast_04",
    ]:
        assert expected in lut_ids
    for item in res_json["data"]:
        assert item["lut_url"].startswith("/static/luts/")
        assert len(item["md5"]) == 32
