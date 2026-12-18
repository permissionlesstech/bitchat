import Foundation

/// The one-tap "quick join" suggestion in the Places tab: a region-level
/// (2-character) geohash channel derived locally from the device's locale and
/// timezone — no location access, no GPS, no network queries.
///
/// This replaced an earlier curated list of heavily censored countries. A
/// hand-picked roster invites disputes over who is on it and goes stale
/// with every political shift; deriving the suggestion from the locale and
/// timezone gives every country the same treatment under one neutral rule.
///
/// For large multi-timezone countries (such as US, CA, AU, BR, RU, MX, ID, CN,
/// KZ), the device timezone narrows the suggestion from a single nationwide
/// metro to the regional hub for that timezone (for example, `US` +
/// `America/Los_Angeles` → `#9q` instead of `#dr`). Unrecognized, UTC/GMT, or
/// out-of-country timezones fall back to the country default in `regionCells`
/// so shared IANA aliases never cross country boundaries.
///
/// Quick join is channel discovery, not protection: region cells are
/// public, well known, and trivially enumerable, so the suggested channel
/// must be assumed watched. Joining it hides nothing and bypasses nothing.
struct QuickJoinSuggestion: Equatable, Sendable {
    let regionCode: String
    let geohash: String

    /// Regional-indicator flag emoji derived from the ISO code.
    var flag: String {
        regionCode.unicodeScalars.reduce(into: "") { result, scalar in
            if let indicator = Unicode.Scalar(127397 + scalar.value) {
                result.unicodeScalars.append(indicator)
            }
        }
    }

    var localizedName: String {
        localizedName(in: .current)
    }

    func localizedName(in locale: Locale) -> String {
        locale.localizedString(forRegionCode: regionCode) ?? regionCode
    }

    /// The suggestion for the device's region and timezone, or nil when the
    /// region is unknown or unmapped (the section is hidden then).
    static func current(
        for locale: Locale = .current,
        timeZone: TimeZone = .current
    ) -> QuickJoinSuggestion? {
        guard let code = locale.region?.identifier.uppercased(),
              let defaultCell = regionCells[code] else { return nil }
        let geohash = regionalTimeZoneCells[code]?[timeZone.identifier] ?? defaultCell
        return QuickJoinSuggestion(regionCode: code, geohash: geohash)
    }

    /// Returns the quick-join suggestion unless its geohash is already covered
    /// by `existingGeohashes` (such as the user's nearby GPS channels or saved
    /// bookmarks), preventing duplicate rows in the Places tab.
    static func visible(
        for locale: Locale = .current,
        timeZone: TimeZone = .current,
        excluding existingGeohashes: some Sequence<String>
    ) -> QuickJoinSuggestion? {
        guard let suggestion = current(for: locale, timeZone: timeZone) else { return nil }
        let target = suggestion.geohash.lowercased()
        if existingGeohashes.contains(where: { $0.lowercased() == target }) {
            return nil
        }
        return suggestion
    }

    /// Country-scoped IANA timezone → 2-character geohash overrides for large
    /// multi-timezone countries. Scoped by ISO region code so shared cross-border
    /// IANA zone aliases never override another country's default cell.
    ///
    /// Cells are 11.25° × 5.625° (~1,250 km); each timezone maps to the 2-char
    /// cell of that zone's primary metro/regional hub.
    private static let regionalTimeZoneCells: [String: [String: String]] = [
        "US": [
            // Pacific (Los Angeles / San Francisco)
            "America/Los_Angeles": "9q", "US/Pacific": "9q",
            // Central & Great Lakes (Chicago / Detroit / Indianapolis)
            "America/Chicago": "dp", "US/Central": "dp",
            "America/Detroit": "dp", "US/Michigan": "dp",
            "America/Indiana/Indianapolis": "dp", "America/Indiana/Knox": "dp",
            "America/Indiana/Marengo": "dp", "America/Indiana/Petersburg": "dp",
            "America/Indiana/Tell_City": "dp", "America/Indiana/Vevay": "dp",
            "America/Indiana/Vincennes": "dp", "America/Indiana/Winamac": "dp",
            "US/Indiana-Starke": "dp", "America/Menominee": "dp",
            "America/North_Dakota/Beulah": "dp", "America/North_Dakota/Center": "dp",
            "America/North_Dakota/New_Salem": "dp",
            // Mountain (Denver) & Arizona (Phoenix)
            "America/Denver": "9x", "US/Mountain": "9x",
            "America/Boise": "9x", "America/Shiprock": "9x",
            "America/Phoenix": "9t", "US/Arizona": "9t",
            // Alaska (Anchorage) & Hawaii (Honolulu)
            "America/Anchorage": "bd", "America/Juneau": "bd",
            "America/Sitka": "bd", "America/Metlakatla": "bd",
            "America/Nome": "bd", "America/Yakutat": "bd",
            "America/Adak": "bd", "US/Alaska": "bd", "US/Aleutian": "bd",
            "Pacific/Honolulu": "87", "US/Hawaii": "87"
        ],
        "CA": [
            // Pacific (Vancouver)
            "America/Vancouver": "c2", "Canada/Pacific": "c2",
            "America/Creston": "c2", "America/Dawson_Creek": "c2",
            "America/Fort_Nelson": "c2",
            // Mountain (Calgary / Edmonton)
            "America/Edmonton": "c3", "Canada/Mountain": "c3",
            "America/Yellowknife": "c3", "America/Inuvik": "c3",
            "America/Cambridge_Bay": "c3",
            // Saskatchewan (Regina)
            "America/Regina": "c8", "America/Swift_Current": "c8",
            "Canada/Saskatchewan": "c8",
            // Central (Winnipeg)
            "America/Winnipeg": "cb", "Canada/Central": "cb",
            "America/Rainy_River": "cb", "America/Rankin_Inlet": "cb",
            "America/Resolute": "cb",
            // Quebec (Montreal)
            "America/Montreal": "f2",
            // Atlantic (Halifax)
            "America/Halifax": "dx", "Canada/Atlantic": "dx",
            "America/Moncton": "dx", "America/Glace_Bay": "dx",
            "America/Goose_Bay": "dx", "America/Blanc-Sablon": "dx",
            // Newfoundland (St. John's)
            "America/St_Johns": "fb", "Canada/Newfoundland": "fb",
            // Yukon (Whitehorse) & Nunavut (Iqaluit)
            "America/Whitehorse": "bf", "America/Dawson": "bf", "Canada/Yukon": "bf",
            "America/Iqaluit": "f7", "America/Pangnirtung": "f7"
        ],
        "AU": [
            // Western Australia (Perth)
            "Australia/Perth": "qd", "Australia/West": "qd", "Australia/Eucla": "qd",
            // Victoria & South Australia (Melbourne / Adelaide both fall in r1)
            "Australia/Melbourne": "r1", "Australia/Victoria": "r1",
            "Australia/Adelaide": "r1", "Australia/South": "r1",
            // Queensland (Brisbane)
            "Australia/Brisbane": "r7", "Australia/Queensland": "r7",
            "Australia/Lindeman": "r7",
            // Northern Territory (Darwin)
            "Australia/Darwin": "qv", "Australia/North": "qv",
            // Tasmania (Hobart)
            "Australia/Hobart": "r2", "Australia/Tasmania": "r2",
            "Australia/Currie": "r2"
        ],
        "BR": [
            // Northeast
            "America/Fortaleza": "7p",
            "America/Recife": "7n", "America/Maceio": "7n",
            "America/Bahia": "7j",
            // North / Amazon
            "America/Belem": "6z", "America/Santarem": "6z",
            "America/Manaus": "6x", "America/Boa_Vista": "6x", "Brazil/West": "6x",
            "America/Porto_Velho": "6w",
            "America/Rio_Branco": "6q", "America/Eirunepe": "6q", "Brazil/Acre": "6q",
            // Central-West
            "America/Cuiaba": "6v", "America/Campo_Grande": "6u",
            // Fernando de Noronha
            "America/Noronha": "7r", "Brazil/DeNoronha": "7r"
        ],
        "RU": [
            "Europe/Kaliningrad": "u3",
            "Europe/Volgograd": "ub",
            "Europe/Samara": "v1", "Europe/Saratov": "v1",
            "Europe/Ulyanovsk": "v1", "Europe/Astrakhan": "v1",
            "Asia/Yekaterinburg": "v6",
            "Asia/Omsk": "v9",
            "Asia/Novosibirsk": "vc", "Asia/Barnaul": "vc",
            "Asia/Novokuznetsk": "vc", "Asia/Tomsk": "vc",
            "Asia/Krasnoyarsk": "y1",
            "Asia/Irkutsk": "y3",
            "Asia/Yakutsk": "yg", "Asia/Khandyga": "yg", "Asia/Chita": "yg",
            "Asia/Vladivostok": "wz", "Asia/Ust-Nera": "wz",
            "Asia/Sakhalin": "z0",
            "Asia/Magadan": "z6", "Asia/Srednekolymsk": "z6",
            "Asia/Kamchatka": "z9",
            "Asia/Anadyr": "zg"
        ],
        "MX": [
            "America/Tijuana": "9m", "America/Santa_Isabel": "9m", "Mexico/BajaNorte": "9m",
            "America/Hermosillo": "9t", "America/Chihuahua": "9t",
            "America/Ciudad_Juarez": "9t", "America/Ojinaga": "9t",
            "America/Mazatlan": "9s", "Mexico/BajaSur": "9s",
            "America/Monterrey": "9u", "America/Matamoros": "9u",
            "America/Cancun": "d5", "America/Merida": "d5"
        ],
        "ID": [
            "Asia/Pontianak": "qr",
            "Asia/Makassar": "qx",
            "Asia/Jayapura": "rp"
        ],
        "CN": [
            // Asia/Shanghai is used nationwide and intentionally keeps default "wx".
            "Asia/Urumqi": "tz", "Asia/Kashgar": "tz"
        ],
        "KZ": [
            "Asia/Aqtobe": "v2",
            "Asia/Atyrau": "v0",
            "Asia/Oral": "v1",
            "Asia/Aqtau": "tp"
        ],
        "ES": [
            "Atlantic/Canary": "es"
        ],
        "PT": [
            "Atlantic/Azores": "eq",
            "Atlantic/Madeira": "et"
        ],
        "CL": [
            "America/Punta_Arenas": "4q",
            "Pacific/Easter": "3e"
        ],
        "EC": [
            "Pacific/Galapagos": "3z"
        ]
    ]

    /// ISO 3166-1 alpha-2 region → the 2-character geohash cell over the
    /// country's main population center — the largest metro, not always the
    /// capital (US → New York, TR → Istanbul, MM → Yangon), because that is
    /// the cell where a country's channel actually forms. Used as the default
    /// for single-timezone countries and as the fallback when `timeZone` does
    /// not narrow the region further.
    ///
    /// Coverage is every UN member state plus inhabited territories a
    /// device locale plausibly reports; a missing code just hides the row.
    /// Cells are 11.25° × 5.625°, so city-level coordinates are ample. The
    /// table is generated by geohashing each center's coordinates; the
    /// twelve entries the earlier roster shipped were independently
    /// verified in review and reproduce unchanged, and entries near a cell
    /// boundary were checked by hand. Distinct countries can legitimately
    /// share a cell (Seoul and Pyongyang are both "wy") — cells are big.
    private static let regionCells: [String: String] = [
        "AD": "sp", "AE": "th", "AF": "tw", "AG": "de",
        "AL": "sr", "AM": "sz", "AO": "kq", "AR": "69",
        "AT": "u2", "AU": "r3", "AW": "d6", "AZ": "tp",
        "BA": "sr", "BB": "dd", "BD": "wh", "BE": "u1",
        "BF": "ef", "BG": "sx", "BH": "th", "BI": "kx",
        "BJ": "s1", "BM": "dt", "BN": "w8", "BO": "6s",
        "BR": "6g", "BS": "dk", "BT": "tu", "BW": "ke",
        "BY": "u9", "BZ": "d5", "CA": "dp", "CD": "kr",
        "CF": "s2", "CG": "kr", "CH": "u0", "CI": "eb",
        "CL": "66", "CM": "s0", "CN": "wx", "CO": "d2",
        "CR": "d1", "CU": "dh", "CV": "e6", "CW": "d6",
        "CY": "sw", "CZ": "u2", "DE": "u3", "DJ": "sf",
        "DK": "u3", "DM": "dd", "DO": "d7", "DZ": "sn",
        "EC": "6p", "EE": "ud", "EG": "st", "ER": "sf",
        "ES": "ez", "ET": "sc", "FI": "ud", "FJ": "ru",
        "FM": "x9", "FO": "gg", "FR": "u0", "GA": "s0",
        "GB": "gc", "GD": "dd", "GE": "sz", "GF": "db",
        "GG": "gb", "GH": "eb", "GI": "ey", "GL": "fg",
        "GM": "ed", "GN": "e9", "GP": "dd", "GQ": "s0",
        "GR": "sw", "GT": "9f", "GU": "x4", "GW": "ed",
        "GY": "d9", "HK": "we", "HN": "d4", "HR": "u2",
        "HT": "d7", "HU": "u2", "ID": "qq", "IE": "gc",
        "IL": "sv", "IM": "gc", "IN": "tt", "IQ": "sv",
        "IR": "tn", "IS": "ge", "IT": "sr", "JE": "gb",
        "JM": "d7", "JO": "sv", "JP": "xn", "KE": "kz",
        "KG": "tx", "KH": "w6", "KI": "xb", "KM": "kv",
        "KN": "de", "KP": "wy", "KR": "wy", "KW": "tj",
        "KY": "d5", "KZ": "tx", "LA": "w7", "LB": "sy",
        "LC": "dd", "LI": "u0", "LK": "tc", "LR": "ec",
        "LS": "kd", "LT": "u9", "LU": "u0", "LV": "ud",
        "LY": "sm", "MA": "ev", "MC": "sp", "MD": "u8",
        "ME": "sr", "MG": "mh", "MH": "xc", "MK": "sr",
        "ML": "ef", "MM": "w4", "MN": "y2", "MO": "we",
        "MQ": "dd", "MR": "ee", "MT": "sq", "MU": "mk",
        "MV": "t8", "MW": "kv", "MX": "9g", "MY": "w2",
        "MZ": "ke", "NA": "k7", "NC": "rs", "NE": "s4",
        "NG": "s1", "NI": "d4", "NL": "u1", "NO": "u4",
        "NP": "tu", "NR": "rx", "NZ": "rc", "OM": "tk",
        "PA": "d1", "PE": "6m", "PF": "2s", "PG": "rq",
        "PH": "wd", "PK": "tk", "PL": "u3", "PR": "de",
        "PS": "sv", "PT": "ey", "PW": "wc", "PY": "6e",
        "QA": "th", "RE": "mh", "RO": "sx", "RS": "sr",
        "RU": "uc", "RW": "kx", "SA": "th", "SB": "rw",
        "SC": "mp", "SD": "sd", "SE": "u6", "SG": "w2",
        "SI": "u2", "SK": "u2", "SL": "e9", "SM": "sr",
        "SN": "ed", "SO": "t0", "SR": "dc", "SS": "s8",
        "ST": "s0", "SV": "d4", "SY": "sv", "SZ": "ke",
        "TD": "s6", "TG": "s1", "TH": "w4", "TJ": "tw",
        "TL": "qy", "TM": "tq", "TN": "sn", "TO": "2h",
        "TR": "sx", "TT": "d9", "TV": "ry", "TW": "ws",
        "TZ": "ky", "UA": "u8", "UG": "s8", "US": "dr",
        "UY": "6c", "UZ": "tx", "VA": "sr", "VC": "dd",
        "VE": "d9", "VI": "de", "VN": "w7", "VU": "rs",
        "WS": "2j", "XK": "sr", "YE": "sf", "YT": "mj",
        "ZA": "ke", "ZM": "kt", "ZW": "ks"
    ]
}
