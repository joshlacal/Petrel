package blue.catbird.petrel.bsky

/**
 * Unicode 17.0.0 UAX #29 Grapheme Cluster Break tables (including GB9c Indic conjuncts),
 * Unicode General Category `Punctuation` (`\p{P}`), ECMAScript `\s` whitespace, and
 * IANA Top-Level Domain (`2026111100`) lookup tables shared by [RichText] and [ModerationEngine].
 */
internal object BskyUnicodeAndTlds {

    private fun decodeRanges(spec: String): IntArray {
        if (spec.isEmpty()) return IntArray(0)
        val tokens = spec.split(',')
        val arr = IntArray(tokens.size * 2)
        var idx = 0
        for (tok in tokens) {
            val dash = tok.indexOf('-')
            if (dash < 0) {
                val v = tok.toInt(16)
                arr[idx++] = v
                arr[idx++] = v
            } else {
                arr[idx++] = tok.substring(0, dash).toInt(16)
                arr[idx++] = tok.substring(dash + 1).toInt(16)
            }
        }
        return arr
    }

    private fun inRanges(cp: Int, ranges: IntArray): Boolean {
        var lo = 0
        var hi = (ranges.size ushr 1) - 1
        while (lo <= hi) {
            val mid = (lo + hi) ushr 1
            val start = ranges[mid shl 1]
            val end = ranges[(mid shl 1) + 1]
            when {
                cp < start -> hi = mid - 1
                cp > end -> lo = mid + 1
                else -> return true
            }
        }
        return false
    }
    private val PUNCTUATION_RANGES: IntArray by lazy {
        decodeRanges(
            "21-23,25-2a,2c-2f,3a-3b,3f-40,5b-5d,5f,7b,7d,a1,a7,ab,b6-b7,bb,bf,37e,387,55a-55f,589-58a,5be,5c0,5c" +
            "3,5c6,5f3-5f4,609-60a,60c-60d,61b,61d-61f,66a-66d,6d4,700-70d,7f7-7f9,830-83e,85e,964-965,970,9fd,a7" +
            "6,af0,c77,c84,df4,e4f,e5a-e5b,f04-f12,f14,f3a-f3d,f85,fd0-fd4,fd9-fda,104a-104f,10fb,1360-1368,1400," +
            "166e,169b-169c,16eb-16ed,1735-1736,17d4-17d6,17d8-17da,1800-180a,1944-1945,1a1e-1a1f,1aa0-1aa6,1aa8-" +
            "1aad,1b4e-1b4f,1b5a-1b60,1b7d-1b7f,1bfc-1bff,1c3b-1c3f,1c7e-1c7f,1cc0-1cc7,1cd3,2010-2027,2030-2043," +
            "2045-2051,2053-205e,207d-207e,208d-208e,2308-230b,2329-232a,2768-2775,27c5-27c6,27e6-27ef,2983-2998," +
            "29d8-29db,29fc-29fd,2cf9-2cfc,2cfe-2cff,2d70,2e00-2e2e,2e30-2e4f,2e52-2e5d,3001-3003,3008-3011,3014-" +
            "301f,3030,303d,30a0,30fb,a4fe-a4ff,a60d-a60f,a673,a67e,a6f2-a6f7,a874-a877,a8ce-a8cf,a8f8-a8fa,a8fc," +
            "a92e-a92f,a95f,a9c1-a9cd,a9de-a9df,aa5c-aa5f,aade-aadf,aaf0-aaf1,abeb,fd3e-fd3f,fe10-fe19,fe30-fe52," +
            "fe54-fe61,fe63,fe68,fe6a-fe6b,ff01-ff03,ff05-ff0a,ff0c-ff0f,ff1a-ff1b,ff1f-ff20,ff3b-ff3d,ff3f,ff5b," +
            "ff5d,ff5f-ff65,10100-10102,1039f,103d0,1056f,10857,1091f,1093f,10a50-10a58,10a7f,10af0-10af6,10b39-1" +
            "0b3f,10b99-10b9c,10d6e,10ead,10ed0,10f55-10f59,10f86-10f89,11047-1104d,110bb-110bc,110be-110c1,11140" +
            "-11143,11174-11175,111c5-111c8,111cd,111db,111dd-111df,11238-1123d,112a9,113d4-113d5,113d7-113d8,114" +
            "4b-1144f,1145a-1145b,1145d,114c6,115c1-115d7,11641-11643,11660-1166c,116b9,1173c-1173e,1183b,11944-1" +
            "1946,119e2,11a3f-11a46,11a9a-11a9c,11a9e-11aa2,11b00-11b09,11be1,11c41-11c45,11c70-11c71,11ef7-11ef8" +
            ",11f43-11f4f,11fff,12470-12474,12ff1-12ff2,16a6e-16a6f,16af5,16b37-16b3b,16b44,16d6d-16d6f,16e97-16e" +
            "9a,16fe2,1bc9f,1da87-1da8b,1e5ff,1e95e-1e95f"
        )
    }
    private val GCB_CONTROL: IntArray by lazy {
        decodeRanges(
            "0-9,b-c,e-1f,7f-9f,ad,61c,180e,200b,200e-200f,2028-202e,2060-206f,feff,fff0-fffb,13430-1343f,1bca0-1" +
            "bca3,1d173-1d17a,e0000-e001f,e0080-e00ff,e01f0-e0fff"
        )
    }
    private val GCB_EXTEND: IntArray by lazy {
        decodeRanges(
            "300-36f,483-489,591-5bd,5bf,5c1-5c2,5c4-5c5,5c7,610-61a,64b-65f,670,6d6-6dc,6df-6e4,6e7-6e8,6ea-6ed," +
            "711,730-74a,7a6-7b0,7eb-7f3,7fd,816-819,81b-823,825-827,829-82d,859-85b,897-89f,8ca-8e1,8e3-902,93a," +
            "93c,941-948,94d,951-957,962-963,981,9bc,9be,9c1-9c4,9cd,9d7,9e2-9e3,9fe,a01-a02,a3c,a41-a42,a47-a48," +
            "a4b-a4d,a51,a70-a71,a75,a81-a82,abc,ac1-ac5,ac7-ac8,acd,ae2-ae3,afa-aff,b01,b3c,b3e-b3f,b41-b44,b4d," +
            "b55-b57,b62-b63,b82,bbe,bc0,bcd,bd7,c00,c04,c3c,c3e-c40,c46-c48,c4a-c4d,c55-c56,c62-c63,c81,cbc,cbf-" +
            "cc0,cc2,cc6-cc8,cca-ccd,cd5-cd6,ce2-ce3,d00-d01,d3b-d3c,d3e,d41-d44,d4d,d57,d62-d63,d81,dca,dcf,dd2-" +
            "dd4,dd6,ddf,e31,e34-e3a,e47-e4e,eb1,eb4-ebc,ec8-ece,f18-f19,f35,f37,f39,f71-f7e,f80-f84,f86-f87,f8d-" +
            "f97,f99-fbc,fc6,102d-1030,1032-1037,1039-103a,103d-103e,1058-1059,105e-1060,1071-1074,1082,1085-1086" +
            ",108d,109d,135d-135f,1712-1715,1732-1734,1752-1753,1772-1773,17b4-17b5,17b7-17bd,17c6,17c9-17d3,17dd" +
            ",180b-180d,180f,1885-1886,18a9,1920-1922,1927-1928,1932,1939-193b,1a17-1a18,1a1b,1a56,1a58-1a5e,1a60" +
            ",1a62,1a65-1a6c,1a73-1a7c,1a7f,1ab0-1add,1ae0-1aeb,1b00-1b03,1b34-1b3d,1b42-1b44,1b6b-1b73,1b80-1b81" +
            ",1ba2-1ba5,1ba8-1bad,1be6,1be8-1be9,1bed,1bef-1bf3,1c2c-1c33,1c36-1c37,1cd0-1cd2,1cd4-1ce0,1ce2-1ce8" +
            ",1ced,1cf4,1cf8-1cf9,1dc0-1dff,200c,20d0-20f0,2cef-2cf1,2d7f,2de0-2dff,302a-302f,3099-309a,a66f-a672" +
            ",a674-a67d,a69e-a69f,a6f0-a6f1,a802,a806,a80b,a825-a826,a82c,a8c4-a8c5,a8e0-a8f1,a8ff,a926-a92d,a947" +
            "-a951,a953,a980-a982,a9b3,a9b6-a9b9,a9bc-a9bd,a9c0,a9e5,aa29-aa2e,aa31-aa32,aa35-aa36,aa43,aa4c,aa7c" +
            ",aab0,aab2-aab4,aab7-aab8,aabe-aabf,aac1,aaec-aaed,aaf6,abe5,abe8,abed,f870-f87f,f884-f899,f89f,fb1e" +
            ",fe00-fe0f,fe20-fe2f,ff9e-ff9f,101fd,102e0,10376-1037a,10a01-10a03,10a05-10a06,10a0c-10a0f,10a38-10a" +
            "3a,10a3f,10ae5-10ae6,10d24-10d27,10d69-10d6d,10eab-10eac,10efa-10eff,10f46-10f50,10f82-10f85,11001,1" +
            "1038-11046,11070,11073-11074,1107f-11081,110b3-110b6,110b9-110ba,110c2,11100-11102,11127-1112b,1112d" +
            "-11134,11173,11180-11181,111b6-111be,111c0,111c9-111cc,111cf,1122f-11231,11234-11237,1123e,11241,112" +
            "df,112e3-112ea,11300-11301,1133b-1133c,1133e,11340,1134d,11357,11366-1136c,11370-11374,113b8,113bb-1" +
            "13c0,113c2,113c5,113c7-113c9,113ce-113d0,113d2,113e1-113e2,11438-1143f,11442-11444,11446,1145e,114b0" +
            ",114b3-114b8,114ba,114bd,114bf-114c0,114c2-114c3,115af,115b2-115b5,115bc-115bd,115bf-115c0,115dc-115" +
            "dd,11633-1163a,1163d,1163f-11640,116ab,116ad,116b0-116b7,1171d,1171f,11722-11725,11727-1172b,1182f-1" +
            "1837,11839-1183a,11930,1193b-1193e,11943,119d4-119d7,119da-119db,119e0,11a01-11a0a,11a33-11a38,11a3b" +
            "-11a3e,11a47,11a51-11a56,11a59-11a5b,11a8a-11a96,11a98-11a99,11b60,11b62-11b64,11b66,11c30-11c36,11c" +
            "38-11c3d,11c3f,11c92-11ca7,11caa-11cb0,11cb2-11cb3,11cb5-11cb6,11d31-11d36,11d3a,11d3c-11d3d,11d3f-1" +
            "1d45,11d47,11d90-11d91,11d95,11d97,11ef3-11ef4,11f00-11f01,11f36-11f3a,11f40-11f42,11f5a,13440,13447" +
            "-13455,1611e-16129,1612d-1612f,16af0-16af4,16b30-16b36,16f4f,16f8f-16f92,16fe4,16ff0-16ff1,1bc9d-1bc" +
            "9e,1cf00-1cf2d,1cf30-1cf46,1d165-1d169,1d16d-1d172,1d17b-1d182,1d185-1d18b,1d1aa-1d1ad,1d242-1d244,1" +
            "da00-1da36,1da3b-1da6c,1da75,1da84,1da9b-1da9f,1daa1-1daaf,1e000-1e006,1e008-1e018,1e01b-1e021,1e023" +
            "-1e024,1e026-1e02a,1e08f,1e130-1e136,1e2ae,1e2ec-1e2ef,1e4ec-1e4ef,1e5ee-1e5ef,1e6e3,1e6e6,1e6ee-1e6" +
            "ef,1e6f5,1e8d0-1e8d6,1e944-1e94a,1f3fb-1f3ff,e0020-e007f,e0100-e01ef"
        )
    }
    private val GCB_L: IntArray by lazy {
        decodeRanges(
            "1100-115f,a960-a97c"
        )
    }
    private val GCB_V: IntArray by lazy {
        decodeRanges(
            "1160-11a7,d7b0-d7c6,16d63,16d67-16d6a"
        )
    }
    private val GCB_T: IntArray by lazy {
        decodeRanges(
            "11a8-11ff,d7cb-d7fb"
        )
    }
    private val GCB_SPACING_MARK: IntArray by lazy {
        decodeRanges(
            "903,93b,93e-940,949-94c,94e-94f,982-983,9bf-9c0,9c7-9c8,9cb-9cc,a03,a3e-a40,a83,abe-ac0,ac9,acb-acc," +
            "b02-b03,b40,b47-b48,b4b-b4c,bbf,bc1-bc2,bc6-bc8,bca-bcc,c01-c03,c41-c44,c82-c83,cbe,cc1,cc3-cc4,cf3," +
            "d02-d03,d3f-d40,d46-d48,d4a-d4c,d82-d83,dd0-dd1,dd8-dde,df2-df3,e33,eb3,f3e-f3f,f7f,1031,103b-103c,1" +
            "056-1057,1084,17b6,17be-17c5,17c7-17c8,1923-1926,1929-192b,1930-1931,1933-1938,1a19-1a1a,1a55,1a57,1" +
            "a6d-1a72,1b04,1b3e-1b41,1b82,1ba1,1ba6-1ba7,1be7,1bea-1bec,1bee,1c24-1c2b,1c34-1c35,1ce1,1cf7,a823-a" +
            "824,a827,a880-a881,a8b4-a8c3,a952,a983,a9b4-a9b5,a9ba-a9bb,a9be-a9bf,aa2f-aa30,aa33-aa34,aa4d,aaeb,a" +
            "aee-aaef,aaf5,abe3-abe4,abe6-abe7,abe9-abea,abec,11000,11002,11082,110b0-110b2,110b7-110b8,1112c,111" +
            "45-11146,11182,111b3-111b5,111bf,111ce,1122c-1122e,11232-11233,112e0-112e2,11302-11303,1133f,11341-1" +
            "1344,11347-11348,1134b-1134c,11362-11363,113b9-113ba,113ca,113cc-113cd,11435-11437,11440-11441,11445" +
            ",114b1-114b2,114b9,114bb-114bc,114be,114c1,115b0-115b1,115b8-115bb,115be,11630-11632,1163b-1163c,116" +
            "3e,116ac,116ae-116af,1171e,11726,1182c-1182e,11838,11931-11935,11937-11938,11940,11942,119d1-119d3,1" +
            "19dc-119df,119e4,11a39,11a57-11a58,11a97,11b61,11b65,11b67,11c2f,11c3e,11ca9,11cb1,11cb4,11d8a-11d8e" +
            ",11d93-11d94,11d96,11ef5-11ef6,11f03,11f34-11f35,11f3e-11f3f,1612a-1612c,16f51-16f87"
        )
    }
    private val GCB_PREPEND: IntArray by lazy {
        decodeRanges(
            "600-605,6dd,70f,890-891,8e2,d4e,110bd,110cd,111c2-111c3,113d1,1193f,11941,11a84-11a89,11d46,11f02"
        )
    }
    private val EXTENDED_PICTOGRAPHIC: IntArray by lazy {
        decodeRanges(
            "a9,ae,203c,2049,2122,2139,2194-2199,21a9-21aa,231a-231b,2328,23cf,23e9-23f3,23f8-23fa,24c2,25aa-25ab" +
            ",25b6,25c0,25fb-25fe,2600-2604,260e,2611,2614-2615,2618,261d,2620,2622-2623,2626,262a,262e-262f,2638" +
            "-263a,2640,2642,2648-2653,265f-2660,2663,2665-2666,2668,267b,267e-267f,2692-2697,2699,269b-269c,26a0" +
            "-26a1,26a7,26aa-26ab,26b0-26b1,26bd-26be,26c4-26c5,26c8,26ce-26cf,26d1,26d3-26d4,26e9-26ea,26f0-26f5" +
            ",26f7-26fa,26fd,2702,2705,2708-270d,270f,2712,2714,2716,271d,2721,2728,2733-2734,2744,2747,274c,274e" +
            ",2753-2755,2757,2763-2764,2795-2797,27a1,27b0,27bf,2934-2935,2b05-2b07,2b1b-2b1c,2b50,2b55,3030,303d" +
            ",3297,3299,1f004,1f02c-1f02f,1f094-1f09f,1f0af-1f0b0,1f0c0,1f0cf-1f0d0,1f0f6-1f0ff,1f170-1f171,1f17e" +
            "-1f17f,1f18e,1f191-1f19a,1f1ae-1f1e5,1f201-1f20f,1f21a,1f22f,1f232-1f23a,1f23c-1f23f,1f249-1f25f,1f2" +
            "66-1f321,1f324-1f393,1f396-1f397,1f399-1f39b,1f39e-1f3f0,1f3f3-1f3f5,1f3f7-1f3fa,1f400-1f4fd,1f4ff-1" +
            "f53d,1f549-1f54e,1f550-1f567,1f56f-1f570,1f573-1f57a,1f587,1f58a-1f58d,1f590,1f595-1f596,1f5a4-1f5a5" +
            ",1f5a8,1f5b1-1f5b2,1f5bc,1f5c2-1f5c4,1f5d1-1f5d3,1f5dc-1f5de,1f5e1,1f5e3,1f5e8,1f5ef,1f5f3,1f5fa-1f6" +
            "4f,1f680-1f6c5,1f6cb-1f6d2,1f6d5-1f6e5,1f6e9,1f6eb-1f6f0,1f6f3-1f6ff,1f7da-1f7ff,1f80c-1f80f,1f848-1" +
            "f84f,1f85a-1f85f,1f888-1f88f,1f8ae-1f8af,1f8bc-1f8bf,1f8c2-1f8cf,1f8d9-1f8ff,1f90c-1f93a,1f93c-1f945" +
            ",1f947-1f9ff,1fa58-1fa5f,1fa6e-1faff,1fc00-1fffd"
        )
    }
    private val INCB_LINKER: IntArray by lazy {
        decodeRanges(
            "94d,9cd,acd,b4d,c4d,d4d,1039,17d2,1a60,1b44,1bab,a9c0,aaf6,10a3f,11133,113d0,1193e,11a47,11a99,11f42"
        )
    }
    private val INCB_CONSONANT: IntArray by lazy {
        decodeRanges(
            "915-939,958-95f,978-97f,995-9a8,9aa-9b0,9b2,9b6-9b9,9dc-9dd,9df,9f0-9f1,a95-aa8,aaa-ab0,ab2-ab3,ab5-" +
            "ab9,af9,b15-b28,b2a-b30,b32-b33,b35-b39,b5c-b5d,b5f,b71,c15-c28,c2a-c39,c58-c5a,d15-d3a,1000-102a,10" +
            "3f,1050-1055,105a-105d,1061,1065-1066,106e-1070,1075-1081,108e,1780-17b3,1a20-1a54,1b0b-1b0c,1b13-1b" +
            "33,1b45-1b4c,1b83-1ba0,1bae-1baf,1bbb-1bbd,a989-a98b,a98f-a9b2,a9e0-a9e4,a9e7-a9ef,a9fa-a9fe,aa60-aa" +
            "6f,aa71-aa73,aa7a,aa7e-aa7f,aae0-aaea,abc0-abda,10a00,10a10-10a13,10a15-10a17,10a19-10a35,11103-1112" +
            "6,11144,11147,11380-11389,1138b,1138e,11390-113b5,11900-11906,11909,1190c-11913,11915-11916,11918-11" +
            "92f,11a00,11a0b-11a32,11a50,11a5c-11a83,11f04-11f10,11f12-11f33"
        )
    }
    private val INCB_EXTEND: IntArray by lazy {
        decodeRanges(
            "300-36f,483-489,591-5bd,5bf,5c1-5c2,5c4-5c5,5c7,610-61a,64b-65f,670,6d6-6dc,6df-6e4,6e7-6e8,6ea-6ed," +
            "711,730-74a,7a6-7b0,7eb-7f3,7fd,816-819,81b-823,825-827,829-82d,859-85b,897-89f,8ca-8e1,8e3-902,93a," +
            "93c,941-948,951-957,962-963,981,9bc,9be,9c1-9c4,9d7,9e2-9e3,9fe,a01-a02,a3c,a41-a42,a47-a48,a4b-a4d," +
            "a51,a70-a71,a75,a81-a82,abc,ac1-ac5,ac7-ac8,ae2-ae3,afa-aff,b01,b3c,b3e-b3f,b41-b44,b55-b57,b62-b63," +
            "b82,bbe,bc0,bcd,bd7,c00,c04,c3c,c3e-c40,c46-c48,c4a-c4c,c55-c56,c62-c63,c81,cbc,cbf-cc0,cc2,cc6-cc8," +
            "cca-ccd,cd5-cd6,ce2-ce3,d00-d01,d3b-d3c,d3e,d41-d44,d57,d62-d63,d81,dca,dcf,dd2-dd4,dd6,ddf,e31,e34-" +
            "e3a,e47-e4e,eb1,eb4-ebc,ec8-ece,f18-f19,f35,f37,f39,f71-f7e,f80-f84,f86-f87,f8d-f97,f99-fbc,fc6,102d" +
            "-1030,1032-1037,103a,103d-103e,1058-1059,105e-1060,1071-1074,1082,1085-1086,108d,109d,135d-135f,1712" +
            "-1715,1732-1734,1752-1753,1772-1773,17b4-17b5,17b7-17bd,17c6,17c9-17d1,17d3,17dd,180b-180d,180f,1885" +
            "-1886,18a9,1920-1922,1927-1928,1932,1939-193b,1a17-1a18,1a1b,1a56,1a58-1a5e,1a62,1a65-1a6c,1a73-1a7c" +
            ",1a7f,1ab0-1add,1ae0-1aeb,1b00-1b03,1b34-1b3d,1b42-1b43,1b6b-1b73,1b80-1b81,1ba2-1ba5,1ba8-1baa,1bac" +
            "-1bad,1be6,1be8-1be9,1bed,1bef-1bf3,1c2c-1c33,1c36-1c37,1cd0-1cd2,1cd4-1ce0,1ce2-1ce8,1ced,1cf4,1cf8" +
            "-1cf9,1dc0-1dff,200d,20d0-20f0,2cef-2cf1,2d7f,2de0-2dff,302a-302f,3099-309a,a66f-a672,a674-a67d,a69e" +
            "-a69f,a6f0-a6f1,a802,a806,a80b,a825-a826,a82c,a8c4-a8c5,a8e0-a8f1,a8ff,a926-a92d,a947-a951,a953,a980" +
            "-a982,a9b3,a9b6-a9b9,a9bc-a9bd,a9e5,aa29-aa2e,aa31-aa32,aa35-aa36,aa43,aa4c,aa7c,aab0,aab2-aab4,aab7" +
            "-aab8,aabe-aabf,aac1,aaec-aaed,abe5,abe8,abed,fb1e,fe00-fe0f,fe20-fe2f,ff9e-ff9f,101fd,102e0,10376-1" +
            "037a,10a01-10a03,10a05-10a06,10a0c-10a0f,10a38-10a3a,10ae5-10ae6,10d24-10d27,10d69-10d6d,10eab-10eac" +
            ",10efa-10eff,10f46-10f50,10f82-10f85,11001,11038-11046,11070,11073-11074,1107f-11081,110b3-110b6,110" +
            "b9-110ba,110c2,11100-11102,11127-1112b,1112d-11132,11134,11173,11180-11181,111b6-111be,111c0,111c9-1" +
            "11cc,111cf,1122f-11231,11234-11237,1123e,11241,112df,112e3-112ea,11300-11301,1133b-1133c,1133e,11340" +
            ",1134d,11357,11366-1136c,11370-11374,113b8,113bb-113c0,113c2,113c5,113c7-113c9,113ce-113cf,113d2,113" +
            "e1-113e2,11438-1143f,11442-11444,11446,1145e,114b0,114b3-114b8,114ba,114bd,114bf-114c0,114c2-114c3,1" +
            "15af,115b2-115b5,115bc-115bd,115bf-115c0,115dc-115dd,11633-1163a,1163d,1163f-11640,116ab,116ad,116b0" +
            "-116b7,1171d,1171f,11722-11725,11727-1172b,1182f-11837,11839-1183a,11930,1193b-1193d,11943,119d4-119" +
            "d7,119da-119db,119e0,11a01-11a0a,11a33-11a38,11a3b-11a3e,11a51-11a56,11a59-11a5b,11a8a-11a96,11a98,1" +
            "1b60,11b62-11b64,11b66,11c30-11c36,11c38-11c3d,11c3f,11c92-11ca7,11caa-11cb0,11cb2-11cb3,11cb5-11cb6" +
            ",11d31-11d36,11d3a,11d3c-11d3d,11d3f-11d45,11d47,11d90-11d91,11d95,11d97,11ef3-11ef4,11f00-11f01,11f" +
            "36-11f3a,11f40-11f41,11f5a,13440,13447-13455,1611e-16129,1612d-1612f,16af0-16af4,16b30-16b36,16f4f,1" +
            "6f8f-16f92,16fe4,16ff0-16ff1,1bc9d-1bc9e,1cf00-1cf2d,1cf30-1cf46,1d165-1d169,1d16d-1d172,1d17b-1d182" +
            ",1d185-1d18b,1d1aa-1d1ad,1d242-1d244,1da00-1da36,1da3b-1da6c,1da75,1da84,1da9b-1da9f,1daa1-1daaf,1e0" +
            "00-1e006,1e008-1e018,1e01b-1e021,1e023-1e024,1e026-1e02a,1e08f,1e130-1e136,1e2ae,1e2ec-1e2ef,1e4ec-1" +
            "e4ef,1e5ee-1e5ef,1e6e3,1e6e6,1e6ee-1e6ef,1e6f5,1e8d0-1e8d6,1e944-1e94a,1f3fb-1f3ff,e0020-e007f,e0100" +
            "-e01ef"
        )
    }
    val ALL_TLDS: Set<String> by lazy {
        val raw = "aaa aarp abb abbott abbvie abc able abogado abudhabi ac academy accenture accountant accountants aco" +
            " actor ad ads adult ae aeg aero aetna af afl africa ag agakhan agency ai aig airbus airforce airtel " +
            "akdn al alibaba alipay allfinanz allstate ally alsace alstom am amazon americanexpress americanfamil" +
            "y amex amfam amica amsterdam analytics android anquan anz ao aol apartments app apple aq aquarelle a" +
            "r arab aramco archi army arpa art arte as asda asia associates at athleta attorney au auction audi a" +
            "udible audio auspost author auto autos aw aws ax axa az azure ba baby baidu banamex band bank bar ba" +
            "rcelona barclaycard barclays barefoot bargains baseball basketball bauhaus bayern bb bbc bbt bbva bc" +
            "g bcn bd be beats beauty beer berlin best bestbuy bet bf bg bh bharti bi bible bid bike bing bingo b" +
            "io biz bj black blackfriday blockbuster blog bloomberg blue bm bms bmw bn bnpparibas bo boats boehri" +
            "nger bofa bom bond boo book booking bosch bostik boston bot boutique box br bradesco bridgestone bro" +
            "adway broker brother brussels bs bt build builders business buy buzz bv bw by bz bzh ca cab cafe cal" +
            " call calvinklein cam camera camp canon capetown capital capitalone car caravan cards care career ca" +
            "reers cars casa case cash casino cat catering catholic cba cbn cbre cc cd center ceo cern cf cfa cfd" +
            " cg ch chanel channel charity chase chat cheap chintai christmas chrome church ci cipriani circle ci" +
            "sco citadel citi citic city ck cl claims cleaning click clinic clinique clothing cloud club clubmed " +
            "cm cn co coach codes coffee college cologne com commbank community company compare computer comsec c" +
            "ondos construction consulting contact contractors cooking cool coop corsica country coupon coupons c" +
            "ourses cpa cr credit creditcard creditunion cricket crown crs cruise cruises cu cuisinella cv cw cx " +
            "cy cymru cyou cz dad dance data date dating datsun day dclk dds de deal dealer deals degree delivery" +
            " dell deloitte delta democrat dental dentist desi design dev dhl diamonds diet digital direct direct" +
            "ory discount discover dish diy dj dk dm dnp do docs doctor dog domains dot download drive dtv dubai " +
            "dupont durban dvag dvr dz earth eat ec eco edeka edu education ee eg email emerck energy engineer en" +
            "gineering enterprises epson equipment er ericsson erni es esq estate et eu eurovision eus events exc" +
            "hange expert exposed express extraspace fage fail fairwinds faith family fan fans farm farmers fashi" +
            "on fast fedex feedback ferrari ferrero fi fidelity fido film final finance financial fire firestone " +
            "firmdale fish fishing fit fitness fj fk flickr flights flir florist flowers fly fm fo foo food footb" +
            "all ford forex forsale forum foundation fox fr free fresenius frl frogans frontier ftr fujitsu fun f" +
            "und furniture futbol fyi ga gal gallery gallo gallup game games gap garden gay gb gbiz gd gdn ge gea" +
            " gent genting george gf gg ggee gh gi gift gifts gives giving gl glass gle global globo gm gmail gmb" +
            "h gmo gmx gn godaddy gold goldpoint golf goodyear goog google gop got gov gp gq gr grainger graphics" +
            " gratis green gripe grocery group gs gt gu gucci guge guide guitars guru gw gy hair hamburg hangout " +
            "haus hbo hdfc hdfcbank health healthcare help here hermes hiphop hisamitsu hitachi hiv hk hkt hm hn " +
            "hockey holdings holiday homedepot homegoods homes homesense honda horse hospital host hosting hot ho" +
            "tels hotmail house how hr hsbc ht hu hughes hyatt hyundai ibm icbc ice icu id ie ieee ifm ikano il i" +
            "m imamat imdb immo immobilien in inc industries infiniti info ing ink institute insurance insure int" +
            " international intuit investments io ipiranga iq ir irish is ismaili ist istanbul it itau itv jaguar" +
            " java jcb je jeep jetzt jewelry jio jll jm jmp jnj jo jobs joburg jot joy jp jpmorgan jprs juegos ka" +
            "ufen kddi ke kerryhotels kerryproperties kfh kg kh ki kia kids kim kindle kitchen kiwi km kn koeln k" +
            "omatsu kosher kp kpmg kpn kr krd kred kuokgroup kw ky kyoto kz la lacaixa lamborghini lamer land lan" +
            "drover lanxess lasalle lat latino latrobe law lawyer lb lc lds lease leclerc lefrak legal lego lexus" +
            " lgbt li lidl life lifeinsurance lifestyle lighting like lilly limited limo lincoln link live living" +
            " lk llc llp loan loans locker locus lol london lotte lotto love lpl lplfinancial lr ls lt ltd ltda l" +
            "u lundbeck luxe luxury lv ly ma madrid maif maison makeup man management mango map market marketing " +
            "markets marriott marshalls mattel mba mc mckinsey md me med media meet melbourne meme memorial men m" +
            "enu merck merckmsd mg mh miami microsoft mil mini mint mit mitsubishi mk ml mlb mls mm mma mn mo mob" +
            "i mobile moda moe moi mom monash money monster mormon mortgage moscow moto motorcycles mov movie mp " +
            "mq mr ms msd mt mtn mtr mu museum music mv mw mx my mz na nab nagoya name navy nba nc ne nec net net" +
            "bank netflix network neustar new news next nextdirect nexus nf nfl ng ngo nhk ni nico nike nikon nin" +
            "ja nissan nissay nl no nokia norton now nowruz nowtv np nr nra nrw ntt nu nyc nz obi observer office" +
            " okinawa olayan olayangroup ollo om omega one ong onl online ooo open oracle orange org organic orig" +
            "ins osaka otsuka ott ovh pa page panasonic paris pars partners parts party pay pccw pe pet pf pfizer" +
            " pg ph pharmacy phd philips phone photo photography photos physio pics pictet pictures pid pin ping " +
            "pink pioneer pizza pk pl place play playstation plumbing plus pm pn pnc pohl poker politie porn post" +
            " pr praxi press prime pro prod productions prof progressive promo properties property protection pru" +
            " prudential ps pt pub pw pwc py qa qpon quebec quest racing radio re read realestate realtor realty " +
            "recipes red redumbrella rehab reise reisen reit reliance ren rent rentals repair report republican r" +
            "est restaurant review reviews rexroth rich richardli ricoh ril rio rip ro rocks rodeo rogers room rs" +
            " rsvp ru rugby ruhr run rw rwe ryukyu sa saarland safe safety sakura sale salon samsclub samsung san" +
            "dvik sandvikcoromant sanofi sap sarl sas save saxo sb sbi sbs sc scb schaeffler schmidt scholarships" +
            " school schule schwarz science scot sd se search seat secure security seek select sener services sev" +
            "en sew sex sexy sfr sg sh shangrila sharp shell shia shiksha shoes shop shopping shouji show si silk" +
            " sina singles site sj sk ski skin sky skype sl sling sm smart smile sn sncf so soccer social softban" +
            "k software sohu solar solutions song sony soy spa space sport spot sr srl ss st stada staples star s" +
            "tatebank statefarm stc stcgroup stockholm storage store stream studio study style su sucks supplies " +
            "supply support surf surgery suzuki sv swatch swiss sx sy sydney systems sz tab taipei talk taobao ta" +
            "rget tatamotors tatar tattoo tax taxi tc tci td tdk team tech technology tel temasek tennis teva tf " +
            "tg th thd theater theatre tiaa tickets tienda tips tires tirol tj tjmaxx tjx tk tkmaxx tl tm tmall t" +
            "n to today tokyo tools top toray toshiba total tours town toyota toys tr trade trading training trav" +
            "el travelers travelersinsurance trust trv tt tube tui tunes tushu tv tvs tw tz ua ubank ubs ug uk un" +
            "icom university uno uol ups us uy uz va vacations vana vanguard vc ve vegas ventures verisign versic" +
            "herung vet vg vi viajes video vig viking villas vin vip virgin visa vision viva vivo vlaanderen vn v" +
            "odka volvo vote voting voto voyage vu wales walmart walter wang wanggou watch watches weather weathe" +
            "rchannel web webcam weber website wed wedding weibo weir wf whoswho wien wiki williamhill win window" +
            "s wine winners wme woodside work works world wow ws wtc wtf xbox xerox xihuan xin xn--11b4c3d xn--1c" +
            "k2e1b xn--1qqw23a xn--2scrj9c xn--30rr7y xn--3bst00m xn--3ds443g xn--3e0b707e xn--3hcrj9c xn--3pxu8k" +
            " xn--42c2d9a xn--45br5cyl xn--45brj9c xn--45q11c xn--4dbrk0ce xn--4gbrim xn--54b7fta0cc xn--55qw42g " +
            "xn--55qx5d xn--5su34j936bgsg xn--5tzm5g xn--6frz82g xn--6qq986b3xl xn--80adxhks xn--80ao21a xn--80aq" +
            "ecdr1a xn--80asehdb xn--80aswg xn--8y0a063a xn--90a3ac xn--90ae xn--90ais xn--9dbq2a xn--9et52u xn--" +
            "9krt00a xn--b4w605ferd xn--bck1b9a5dre4c xn--c1avg xn--c2br7g xn--cck2b3b xn--cckwcxetd xn--cg4bki x" +
            "n--clchc0ea0b2g2a9gcd xn--czr694b xn--czrs0t xn--czru2d xn--d1acj3b xn--d1alf xn--e1a4c xn--eckvdtc9" +
            "d xn--efvy88h xn--fct429k xn--fhbei xn--fiq228c5hs xn--fiq64b xn--fiqs8s xn--fiqz9s xn--fjq720a xn--" +
            "flw351e xn--fpcrj9c3d xn--fzc2c9e2c xn--fzys8d69uvgm xn--g2xx48c xn--gckr3f0f xn--gecrj9c xn--gk3at1" +
            "e xn--h2breg3eve xn--h2brj9c xn--h2brj9c8c xn--hxt814e xn--i1b6b1a6a2e xn--imr513n xn--io0a7i xn--j1" +
            "aef xn--j1amh xn--j6w193g xn--jlq480n2rg xn--jvr189m xn--kcrx77d1x4a xn--kprw13d xn--kpry57d xn--kpu" +
            "t3i xn--l1acc xn--lgbbat1ad8j xn--mgb9awbf xn--mgba3a3ejt xn--mgba3a4f16a xn--mgba7c0bbn0a xn--mgbaa" +
            "m7a8h xn--mgbab2bd xn--mgbah1a3hjkrd xn--mgbai9azgqp6j xn--mgbayh7gpa xn--mgbbh1a xn--mgbbh1a71e xn-" +
            "-mgbc0a9azcg xn--mgbca7dzdo xn--mgbcpq6gpa1a xn--mgberp4a5d4ar xn--mgbgu82a xn--mgbi4ecexp xn--mgbpl" +
            "2fh xn--mgbt3dhd xn--mgbtx2b xn--mgbx4cd0ab xn--mix891f xn--mk1bu44c xn--mxtq1m xn--ngbc5azd xn--ngb" +
            "e9e0a xn--ngbrx xn--node xn--nqv7f xn--nqv7fs00ema xn--nyqy26a xn--o3cw4h xn--ogbpf8fl xn--otu796d x" +
            "n--p1acf xn--p1ai xn--pgbs0dh xn--pssy2u xn--q7ce6a xn--q9jyb4c xn--qcka1pmc xn--qxa6a xn--qxam xn--" +
            "rhqv96g xn--rovu88b xn--rvc1e0am3e xn--s9brj9c xn--ses554g xn--t60b56a xn--tckwe xn--tiq49xqyj xn--u" +
            "nup4y xn--vermgensberater-ctb xn--vermgensberatung-pwb xn--vhquv xn--vuq861b xn--w4r85el8fhu5dnra xn" +
            "--w4rs40l xn--wgbh1c xn--wgbl6a xn--xhq521b xn--xkc2al3hye2a xn--xkc2dl3a5ee0h xn--y9a3aq xn--yfro4i" +
            "67o xn--ygbi2ammx xn--zfr164b xxx xyz yachts yahoo yamaxun yandex ye yodobashi yoga yokohama you you" +
            "tube yt yun za zappos zara zero zip zm zone zuerich zw"
        raw.split(' ').toHashSet()
    }

    fun isValidDomain(domain: String): Boolean {
        val dot = domain.lastIndexOf('.')
        if (dot < 0 || dot + 1 >= domain.length) return false
        val tld = domain.substring(dot + 1)
        return ALL_TLDS.contains(tld)
    }

    /** Returns `true` if [codePoint] is in Unicode General Category `Punctuation` (`\p{P}`). */
    fun isUnicodePunctuation(codePoint: Int): Boolean = inRanges(codePoint, PUNCTUATION_RANGES)

    /** Returns `true` if [codePoint] is matched by ECMAScript `\s` (`WhiteSpace` + `LineTerminator` + `U+FEFF`). */
    fun isEcmascriptWhitespace(codePoint: Int): Boolean = when (codePoint) {
        0x09, 0x0A, 0x0B, 0x0C, 0x0D, 0x20, 0xA0, 0x1680,
        in 0x2000..0x200A,
        0x2028, 0x2029, 0x202F, 0x205F, 0x3000, 0xFEFF -> true
        else -> false
    }

    /** Returns `true` if every Unicode scalar in [text] is ECMAScript whitespace. */
    fun isBlank(text: String): Boolean {
        var i = 0
        while (i < text.length) {
            val cp = Character.codePointAt(text, i)
            if (!isEcmascriptWhitespace(cp)) return false
            i += Character.charCount(cp)
        }
        return true
    }

    private const val GCB_OTHER = 0
    private const val GCB_CR = 1
    private const val GCB_LF = 2
    private const val GCB_CONTROL_CAT = 3
    private const val GCB_EXTEND_CAT = 4
    private const val GCB_ZWJ = 5
    private const val GCB_PREPEND_CAT = 6
    private const val GCB_SPACING_MARK_CAT = 7
    private const val GCB_L_CAT = 8
    private const val GCB_V_CAT = 9
    private const val GCB_T_CAT = 10
    private const val GCB_LV = 11
    private const val GCB_LVT = 12
    private const val GCB_RI = 13

    private fun classifyGcb(cp: Int): Int = when {
        cp == 0x0D -> GCB_CR
        cp == 0x0A -> GCB_LF
        cp == 0x200D -> GCB_ZWJ
        cp in 0x1F1E6..0x1F1FF -> GCB_RI
        cp in 0xAC00..0xD7A3 -> if ((cp - 0xAC00) % 28 == 0) GCB_LV else GCB_LVT
        inRanges(cp, GCB_EXTEND) -> GCB_EXTEND_CAT
        inRanges(cp, GCB_CONTROL) -> GCB_CONTROL_CAT
        inRanges(cp, GCB_SPACING_MARK) -> GCB_SPACING_MARK_CAT
        inRanges(cp, GCB_PREPEND) -> GCB_PREPEND_CAT
        inRanges(cp, GCB_L) -> GCB_L_CAT
        inRanges(cp, GCB_V) -> GCB_V_CAT
        inRanges(cp, GCB_T) -> GCB_T_CAT
        else -> GCB_OTHER
    }

    private const val INCB_NONE = 0
    private const val INCB_CONSONANT_STATE = 1
    private const val INCB_LINKED = 2

    private fun updateIncb(state: Int, cp: Int): Int = when {
        inRanges(cp, INCB_CONSONANT) -> INCB_CONSONANT_STATE
        inRanges(cp, INCB_LINKER) -> if (state == INCB_CONSONANT_STATE || state == INCB_LINKED) INCB_LINKED else INCB_NONE
        inRanges(cp, INCB_EXTEND) -> state
        else -> INCB_NONE
    }

    private const val EXT_PICT_NONE = 0
    private const val EXT_PICT_EXTEND = 1
    private const val EXT_PICT_EXTEND_ZWJ = 2

    /**
     * Counts Unicode extended grapheme clusters in [text] per UAX #29 (Unicode 17.0.0, including GB9c Indic conjuncts).
     */
    fun countGraphemes(text: String): Int {
        if (text.isEmpty()) return 0
        val firstCp = Character.codePointAt(text, 0)
        var idx = Character.charCount(firstCp)
        var count = 1
        var prev = classifyGcb(firstCp)
        var extPict = if (inRanges(firstCp, EXTENDED_PICTOGRAPHIC)) EXT_PICT_EXTEND else EXT_PICT_NONE
        var riOdd = prev == GCB_RI
        var incb = updateIncb(INCB_NONE, firstCp)

        while (idx < text.length) {
            val curCp = Character.codePointAt(text, idx)
            idx += Character.charCount(curCp)
            val cur = classifyGcb(curCp)
            val isExtPict = inRanges(curCp, EXTENDED_PICTOGRAPHIC)
            val gb9cJoin = incb == INCB_LINKED && inRanges(curCp, INCB_CONSONANT)
            val emojiZwjJoin = extPict == EXT_PICT_EXTEND_ZWJ && isExtPict

            val noBreak = when {
                prev == GCB_CR && cur == GCB_LF -> true // GB3
                prev == GCB_CONTROL_CAT || prev == GCB_CR || prev == GCB_LF ||
                    cur == GCB_CONTROL_CAT || cur == GCB_CR || cur == GCB_LF -> false // GB4, GB5
                prev == GCB_L_CAT && (cur == GCB_L_CAT || cur == GCB_V_CAT || cur == GCB_LV || cur == GCB_LVT) -> true // GB6
                (prev == GCB_LV || prev == GCB_V_CAT) && (cur == GCB_V_CAT || cur == GCB_T_CAT) -> true // GB7
                (prev == GCB_LVT || prev == GCB_T_CAT) && cur == GCB_T_CAT -> true // GB8
                cur == GCB_EXTEND_CAT || cur == GCB_ZWJ || cur == GCB_SPACING_MARK_CAT -> true // GB9, GB9a
                prev == GCB_PREPEND_CAT -> true // GB9b
                gb9cJoin -> true // GB9c
                emojiZwjJoin -> true // GB11
                prev == GCB_RI && cur == GCB_RI && riOdd -> true // GB12, GB13
                else -> false
            }

            if (noBreak) {
                if (cur == GCB_RI) {
                    riOdd = !riOdd
                }
                extPict = when {
                    cur == GCB_EXTEND_CAT && extPict == EXT_PICT_EXTEND -> EXT_PICT_EXTEND
                    cur == GCB_ZWJ && extPict == EXT_PICT_EXTEND -> EXT_PICT_EXTEND_ZWJ
                    isExtPict -> EXT_PICT_EXTEND
                    else -> EXT_PICT_NONE
                }
            } else {
                count += 1
                extPict = if (isExtPict) EXT_PICT_EXTEND else EXT_PICT_NONE
                riOdd = cur == GCB_RI
            }
            prev = cur
            incb = updateIncb(incb, curCp)
        }
        return count
    }
}
