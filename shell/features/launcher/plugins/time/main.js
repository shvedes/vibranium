// Time engine for AppLauncher: "time in <city>" plus typed-time conversion.
// Pure-JS city parsing, timezone resolution and time conversion - no Qt
// imports, no Intl dependency (Quickshell's QJSEngine has no Intl global,
// so everything the shell path touches is plain string matching plus Date
// arithmetic).
//
// NOTE: live clock formatting for NAMED zones lives in AppLauncher.qml via
// `TZ=<zone> date` (Process), not here, and the format that probe asks for is
// the zone's own dial rather than the OS's (LauncherLib.timeProbeFormat) - so
// the readings formatTimeIn() returns below, pinned to 24 hours for a stable
// test, are not the shape a city row shows. A fixed UTC/GMT offset has no
// zone rules to probe, so the plugin formats that row itself with Date
// arithmetic on the shell-wide `shell.time.format` dial. formatTimeIn() and
// tryTime() are Node/test-only helpers that need Intl and are never called
// from QML. tryConvert() needs no Intl and runs on both paths.
//
// Usage (QML + tests):
//   TimeLib.parseTimeQuery(query) -> null | city string ("" when empty)
//   TimeLib.parseUtcOffset(text) -> null | { display, offsetMin }
//   TimeLib.resolveTimezone(city) -> IANA string | null
//   TimeLib.toDisplayName(city) -> title-cased display string
//   TimeLib.zoneContinent(tz) -> "Europe" for "Europe/Madrid"
//   TimeLib.parseConvertQuery(query) -> null | { time, date, tz }
//   TimeLib.tryConvert(query, now?) -> null | { ok:true, label, sub, ... }
// Usage (Node/tests only, need Intl):
//   TimeLib.formatTimeIn(tz, now?) / TimeLib.tryTime(query, now?)
//
// Matching is case-insensitive: "time in Madrid", "TIME IN BANGKOK" and
// "time in chicago" all resolve, as do "7:55pm cst" and "7:55PM CST".
// The "tiem in" transposition is accepted as "time in" too. Unknown cities
// return ok:false so the caller can render an error entry; a query that is
// neither "time in ...", a fixed "UTC+3"/"GMT-5:30" code, nor a typed
// "<time> <tz>" claims nothing. A fixed offset has no zone rules, so the
// plugin reads it with plain Date arithmetic instead of the TZ probe.

// Explicit city -> IANA map (keys are normalized: lowercased, underscores
// and dashes folded to spaces, whitespace collapsed). Covers capitals,
// major metros and aliases whose names are NOT their zone names
// (beijing -> Asia/Shanghai, new york -> America/New_York, ...). Any other
// zone city (e.g. "oslo" -> Europe/Oslo) resolves dynamically by scanning
// Intl.supportedValuesOf("timeZone") for a matching tail segment.
var CITY_TO_TZ = {
    // Europe
    "london": "Europe/London",
    "paris": "Europe/Paris",
    "berlin": "Europe/Berlin",
    "madrid": "Europe/Madrid",
    "barcelona": "Europe/Madrid",
    "valencia": "Europe/Madrid",
    "seville": "Europe/Madrid",
    "sevilla": "Europe/Madrid",
    "bilbao": "Europe/Madrid",
    "rome": "Europe/Rome",
    "milan": "Europe/Rome",
    "naples": "Europe/Rome",
    "lisbon": "Europe/Lisbon",
    "porto": "Europe/Lisbon",
    "amsterdam": "Europe/Amsterdam",
    "brussels": "Europe/Brussels",
    "vienna": "Europe/Vienna",
    "prague": "Europe/Prague",
    "warsaw": "Europe/Warsaw",
    "krakow": "Europe/Warsaw",
    "budapest": "Europe/Budapest",
    "athens": "Europe/Athens",
    "istanbul": "Europe/Istanbul",
    "ankara": "Europe/Istanbul",
    "moscow": "Europe/Moscow",
    "saint petersburg": "Europe/Moscow",
    "st petersburg": "Europe/Moscow",
    "kyiv": "Europe/Kyiv",
    "kiev": "Europe/Kyiv",
    "stockholm": "Europe/Stockholm",
    "oslo": "Europe/Oslo",
    "copenhagen": "Europe/Copenhagen",
    "helsinki": "Europe/Helsinki",
    "dublin": "Europe/Dublin",
    "zurich": "Europe/Zurich",
    "geneva": "Europe/Zurich",
    "belgrade": "Europe/Belgrade",
    "bucharest": "Europe/Bucharest",
    "sofia": "Europe/Sofia",
    "zagreb": "Europe/Zagreb",
    "sarajevo": "Europe/Sarajevo",
    "skopje": "Europe/Skopje",
    "bratislava": "Europe/Bratislava",
    "ljubljana": "Europe/Ljubljana",
    "riga": "Europe/Riga",
    "vilnius": "Europe/Vilnius",
    "tallinn": "Europe/Tallinn",
    // Asia
    "bangkok": "Asia/Bangkok",
    "tokyo": "Asia/Tokyo",
    "osaka": "Asia/Tokyo",
    "kyoto": "Asia/Tokyo",
    "singapore": "Asia/Singapore",
    "hong kong": "Asia/Hong_Kong",
    "shanghai": "Asia/Shanghai",
    "beijing": "Asia/Shanghai",
    "seoul": "Asia/Seoul",
    "busan": "Asia/Seoul",
    "dubai": "Asia/Dubai",
    "abu dhabi": "Asia/Dubai",
    "doha": "Asia/Qatar",
    "mumbai": "Asia/Kolkata",
    "delhi": "Asia/Kolkata",
    "new delhi": "Asia/Kolkata",
    "kolkata": "Asia/Kolkata",
    "calcutta": "Asia/Kolkata",
    "chennai": "Asia/Kolkata",
    "bangalore": "Asia/Kolkata",
    "bengaluru": "Asia/Kolkata",
    "hyderabad": "Asia/Kolkata",
    "karachi": "Asia/Karachi",
    "lahore": "Asia/Karachi",
    "dhaka": "Asia/Dhaka",
    "jakarta": "Asia/Jakarta",
    "manila": "Asia/Manila",
    "taipei": "Asia/Taipei",
    "kuala lumpur": "Asia/Kuala_Lumpur",
    "hanoi": "Asia/Ho_Chi_Minh",
    "ho chi minh": "Asia/Ho_Chi_Minh",
    "ho chi minh city": "Asia/Ho_Chi_Minh",
    "saigon": "Asia/Ho_Chi_Minh",
    "phnom penh": "Asia/Phnom_Penh",
    "vientiane": "Asia/Vientiane",
    "yangon": "Asia/Yangon",
    "rangoon": "Asia/Yangon",
    "colombo": "Asia/Colombo",
    "kathmandu": "Asia/Kathmandu",
    "riyadh": "Asia/Riyadh",
    "jeddah": "Asia/Riyadh",
    "tel aviv": "Asia/Jerusalem",
    "jerusalem": "Asia/Jerusalem",
    "baghdad": "Asia/Baghdad",
    "tehran": "Asia/Tehran",
    "baku": "Asia/Baku",
    "tbilisi": "Asia/Tbilisi",
    "yerevan": "Asia/Yerevan",
    "almaty": "Asia/Almaty",
    "tashkent": "Asia/Tashkent",
    "ulaanbaatar": "Asia/Ulaanbaatar",
    "kabul": "Asia/Kabul",
    "islamabad": "Asia/Karachi",
    // Americas
    "chicago": "America/Chicago",
    "dallas": "America/Chicago",
    "houston": "America/Chicago",
    "minneapolis": "America/Chicago",
    "new orleans": "America/Chicago",
    "mexico city": "America/Mexico_City",
    "new york": "America/New_York",
    "nyc": "America/New_York",
    "boston": "America/New_York",
    "miami": "America/New_York",
    "atlanta": "America/New_York",
    "washington": "America/New_York",
    "philadelphia": "America/New_York",
    "detroit": "America/Detroit",
    "los angeles": "America/Los_Angeles",
    "san francisco": "America/Los_Angeles",
    "san diego": "America/Los_Angeles",
    "seattle": "America/Los_Angeles",
    "portland": "America/Los_Angeles",
    "las vegas": "America/Los_Angeles",
    "vancouver": "America/Vancouver",
    "denver": "America/Denver",
    "salt lake city": "America/Denver",
    "phoenix": "America/Phoenix",
    "anchorage": "America/Anchorage",
    "honolulu": "Pacific/Honolulu",
    "toronto": "America/Toronto",
    "montreal": "America/Toronto",
    "ottawa": "America/Toronto",
    "calgary": "America/Edmonton",
    "edmonton": "America/Edmonton",
    "winnipeg": "America/Winnipeg",
    "halifax": "America/Halifax",
    "st johns": "America/St_Johns",
    "havana": "America/Havana",
    "kingston": "America/Jamaica",
    "san juan": "America/Puerto_Rico",
    "santo domingo": "America/Santo_Domingo",
    "panama": "America/Panama",
    "san jose": "America/Costa_Rica",
    "guatemala": "America/Guatemala",
    "bogota": "America/Bogota",
    "lima": "America/Lima",
    "quito": "America/Guayaquil",
    "guayaquil": "America/Guayaquil",
    "caracas": "America/Caracas",
    "la paz": "America/La_Paz",
    "santiago": "America/Santiago",
    "buenos aires": "America/Argentina/Buenos_Aires",
    "montevideo": "America/Montevideo",
    "asuncion": "America/Asuncion",
    "sao paulo": "America/Sao_Paulo",
    "rio de janeiro": "America/Sao_Paulo",
    "rio": "America/Sao_Paulo",
    "brasilia": "America/Sao_Paulo",
    "salvador": "America/Bahia",
    // Africa
    "cairo": "Africa/Cairo",
    "lagos": "Africa/Lagos",
    "nairobi": "Africa/Nairobi",
    "johannesburg": "Africa/Johannesburg",
    "cape town": "Africa/Johannesburg",
    "durban": "Africa/Johannesburg",
    "casablanca": "Africa/Casablanca",
    "rabat": "Africa/Casablanca",
    "algiers": "Africa/Algiers",
    "tunis": "Africa/Tunis",
    "tripoli": "Africa/Tripoli",
    "accra": "Africa/Accra",
    "dakar": "Africa/Dakar",
    "addis ababa": "Africa/Addis_Ababa",
    "khartoum": "Africa/Khartoum",
    "kinshasa": "Africa/Kinshasa",
    "luanda": "Africa/Luanda",
    "abidjan": "Africa/Abidjan",
    // Oceania
    "sydney": "Australia/Sydney",
    "melbourne": "Australia/Melbourne",
    "brisbane": "Australia/Brisbane",
    "perth": "Australia/Perth",
    "adelaide": "Australia/Adelaide",
    "darwin": "Australia/Darwin",
    "auckland": "Pacific/Auckland",
    "wellington": "Pacific/Auckland",
    "suva": "Pacific/Fiji",
    "fiji": "Pacific/Fiji",
    "guam": "Pacific/Guam",
    "papeete": "Pacific/Tahiti",
    // Atlantic
    "reykjavik": "Atlantic/Reykjavik"
};

// Fallback zone pool for engines without Intl.supportedValuesOf.
// Quickshell's QJSEngine has no Intl global, so under the shell this
// static list (system tzdata snapshot) is what dynamic tail matching
// scans. Node/tests prefer Intl.supportedValuesOf when present.
var FALLBACK_ZONES = [
    "Africa/Abidjan", "Africa/Accra", "Africa/Addis_Ababa", "Africa/Algiers",
    "Africa/Asmara", "Africa/Asmera", "Africa/Bamako", "Africa/Bangui",
    "Africa/Banjul", "Africa/Bissau", "Africa/Blantyre", "Africa/Brazzaville",
    "Africa/Bujumbura", "Africa/Cairo", "Africa/Casablanca", "Africa/Ceuta",
    "Africa/Conakry", "Africa/Dakar", "Africa/Dar_es_Salaam", "Africa/Djibouti",
    "Africa/Douala", "Africa/El_Aaiun", "Africa/Freetown", "Africa/Gaborone",
    "Africa/Harare", "Africa/Johannesburg", "Africa/Juba", "Africa/Kampala",
    "Africa/Khartoum", "Africa/Kigali", "Africa/Kinshasa", "Africa/Lagos",
    "Africa/Libreville", "Africa/Lome", "Africa/Luanda", "Africa/Lubumbashi",
    "Africa/Lusaka", "Africa/Malabo", "Africa/Maputo", "Africa/Maseru",
    "Africa/Mbabane", "Africa/Mogadishu", "Africa/Monrovia", "Africa/Nairobi",
    "Africa/Ndjamena", "Africa/Niamey", "Africa/Nouakchott", "Africa/Ouagadougou",
    "Africa/Porto-Novo", "Africa/Sao_Tome", "Africa/Timbuktu", "Africa/Tripoli",
    "Africa/Tunis", "Africa/Windhoek", "America/Adak", "America/Anchorage",
    "America/Anguilla", "America/Antigua", "America/Araguaina", "America/Argentina/Buenos_Aires",
    "America/Argentina/Catamarca", "America/Argentina/ComodRivadavia", "America/Argentina/Cordoba", "America/Argentina/Jujuy",
    "America/Argentina/La_Rioja", "America/Argentina/Mendoza", "America/Argentina/Rio_Gallegos", "America/Argentina/Salta",
    "America/Argentina/San_Juan", "America/Argentina/San_Luis", "America/Argentina/Tucuman", "America/Argentina/Ushuaia",
    "America/Aruba", "America/Asuncion", "America/Atikokan", "America/Atka",
    "America/Bahia", "America/Bahia_Banderas", "America/Barbados", "America/Belem",
    "America/Belize", "America/Blanc-Sablon", "America/Boa_Vista", "America/Bogota",
    "America/Boise", "America/Buenos_Aires", "America/Cambridge_Bay", "America/Campo_Grande",
    "America/Cancun", "America/Caracas", "America/Catamarca", "America/Cayenne",
    "America/Cayman", "America/Chicago", "America/Chihuahua", "America/Ciudad_Juarez",
    "America/Coral_Harbour", "America/Cordoba", "America/Costa_Rica", "America/Coyhaique",
    "America/Creston", "America/Cuiaba", "America/Curacao", "America/Danmarkshavn",
    "America/Dawson", "America/Dawson_Creek", "America/Denver", "America/Detroit",
    "America/Dominica", "America/Edmonton", "America/Eirunepe", "America/El_Salvador",
    "America/Ensenada", "America/Fort_Nelson", "America/Fort_Wayne", "America/Fortaleza",
    "America/Glace_Bay", "America/Godthab", "America/Goose_Bay", "America/Grand_Turk",
    "America/Grenada", "America/Guadeloupe", "America/Guatemala", "America/Guayaquil",
    "America/Guyana", "America/Halifax", "America/Havana", "America/Hermosillo",
    "America/Indiana/Indianapolis", "America/Indiana/Knox", "America/Indiana/Marengo", "America/Indiana/Petersburg",
    "America/Indiana/Tell_City", "America/Indiana/Vevay", "America/Indiana/Vincennes", "America/Indiana/Winamac",
    "America/Indianapolis", "America/Inuvik", "America/Iqaluit", "America/Jamaica",
    "America/Jujuy", "America/Juneau", "America/Kentucky/Louisville", "America/Kentucky/Monticello",
    "America/Knox_IN", "America/Kralendijk", "America/La_Paz", "America/Lima",
    "America/Los_Angeles", "America/Louisville", "America/Lower_Princes", "America/Maceio",
    "America/Managua", "America/Manaus", "America/Marigot", "America/Martinique",
    "America/Matamoros", "America/Mazatlan", "America/Mendoza", "America/Menominee",
    "America/Merida", "America/Metlakatla", "America/Mexico_City", "America/Miquelon",
    "America/Moncton", "America/Monterrey", "America/Montevideo", "America/Montreal",
    "America/Montserrat", "America/Nassau", "America/New_York", "America/Nipigon",
    "America/Nome", "America/Noronha", "America/North_Dakota/Beulah", "America/North_Dakota/Center",
    "America/North_Dakota/New_Salem", "America/Nuuk", "America/Ojinaga", "America/Panama",
    "America/Pangnirtung", "America/Paramaribo", "America/Phoenix", "America/Port-au-Prince",
    "America/Port_of_Spain", "America/Porto_Acre", "America/Porto_Velho", "America/Puerto_Rico",
    "America/Punta_Arenas", "America/Rainy_River", "America/Rankin_Inlet", "America/Recife",
    "America/Regina", "America/Resolute", "America/Rio_Branco", "America/Rosario",
    "America/Santa_Isabel", "America/Santarem", "America/Santiago", "America/Santo_Domingo",
    "America/Sao_Paulo", "America/Scoresbysund", "America/Shiprock", "America/Sitka",
    "America/St_Barthelemy", "America/St_Johns", "America/St_Kitts", "America/St_Lucia",
    "America/St_Thomas", "America/St_Vincent", "America/Swift_Current", "America/Tegucigalpa",
    "America/Thule", "America/Thunder_Bay", "America/Tijuana", "America/Toronto",
    "America/Tortola", "America/Vancouver", "America/Virgin", "America/Whitehorse",
    "America/Winnipeg", "America/Yakutat", "America/Yellowknife", "Antarctica/Casey",
    "Antarctica/Davis", "Antarctica/DumontDUrville", "Antarctica/Macquarie", "Antarctica/Mawson",
    "Antarctica/McMurdo", "Antarctica/Palmer", "Antarctica/Rothera", "Antarctica/South_Pole",
    "Antarctica/Syowa", "Antarctica/Troll", "Antarctica/Vostok", "Arctic/Longyearbyen",
    "Asia/Aden", "Asia/Almaty", "Asia/Amman", "Asia/Anadyr",
    "Asia/Aqtau", "Asia/Aqtobe", "Asia/Ashgabat", "Asia/Ashkhabad",
    "Asia/Atyrau", "Asia/Baghdad", "Asia/Bahrain", "Asia/Baku",
    "Asia/Bangkok", "Asia/Barnaul", "Asia/Beirut", "Asia/Bishkek",
    "Asia/Brunei", "Asia/Calcutta", "Asia/Chita", "Asia/Choibalsan",
    "Asia/Chongqing", "Asia/Chungking", "Asia/Colombo", "Asia/Dacca",
    "Asia/Damascus", "Asia/Dhaka", "Asia/Dili", "Asia/Dubai",
    "Asia/Dushanbe", "Asia/Famagusta", "Asia/Gaza", "Asia/Harbin",
    "Asia/Hebron", "Asia/Ho_Chi_Minh", "Asia/Hong_Kong", "Asia/Hovd",
    "Asia/Irkutsk", "Asia/Istanbul", "Asia/Jakarta", "Asia/Jayapura",
    "Asia/Jerusalem", "Asia/Kabul", "Asia/Kamchatka", "Asia/Karachi",
    "Asia/Kashgar", "Asia/Kathmandu", "Asia/Katmandu", "Asia/Khandyga",
    "Asia/Kolkata", "Asia/Krasnoyarsk", "Asia/Kuala_Lumpur", "Asia/Kuching",
    "Asia/Kuwait", "Asia/Macao", "Asia/Macau", "Asia/Magadan",
    "Asia/Makassar", "Asia/Manila", "Asia/Muscat", "Asia/Nicosia",
    "Asia/Novokuznetsk", "Asia/Novosibirsk", "Asia/Omsk", "Asia/Oral",
    "Asia/Phnom_Penh", "Asia/Pontianak", "Asia/Pyongyang", "Asia/Qatar",
    "Asia/Qostanay", "Asia/Qyzylorda", "Asia/Rangoon", "Asia/Riyadh",
    "Asia/Saigon", "Asia/Sakhalin", "Asia/Samarkand", "Asia/Seoul",
    "Asia/Shanghai", "Asia/Singapore", "Asia/Srednekolymsk", "Asia/Taipei",
    "Asia/Tashkent", "Asia/Tbilisi", "Asia/Tehran", "Asia/Tel_Aviv",
    "Asia/Thimbu", "Asia/Thimphu", "Asia/Tokyo", "Asia/Tomsk",
    "Asia/Ujung_Pandang", "Asia/Ulaanbaatar", "Asia/Ulan_Bator", "Asia/Urumqi",
    "Asia/Ust-Nera", "Asia/Vientiane", "Asia/Vladivostok", "Asia/Yakutsk",
    "Asia/Yangon", "Asia/Yekaterinburg", "Asia/Yerevan", "Atlantic/Azores",
    "Atlantic/Bermuda", "Atlantic/Canary", "Atlantic/Cape_Verde", "Atlantic/Faeroe",
    "Atlantic/Faroe", "Atlantic/Jan_Mayen", "Atlantic/Madeira", "Atlantic/Reykjavik",
    "Atlantic/South_Georgia", "Atlantic/St_Helena", "Atlantic/Stanley", "Australia/ACT",
    "Australia/Adelaide", "Australia/Brisbane", "Australia/Broken_Hill", "Australia/Canberra",
    "Australia/Currie", "Australia/Darwin", "Australia/Eucla", "Australia/Hobart",
    "Australia/LHI", "Australia/Lindeman", "Australia/Lord_Howe", "Australia/Melbourne",
    "Australia/NSW", "Australia/North", "Australia/Perth", "Australia/Queensland",
    "Australia/South", "Australia/Sydney", "Australia/Tasmania", "Australia/Victoria",
    "Australia/West", "Australia/Yancowinna", "Brazil/Acre", "Brazil/DeNoronha",
    "Brazil/East", "Brazil/West", "Europe/Amsterdam", "Europe/Andorra",
    "Europe/Astrakhan", "Europe/Athens", "Europe/Belfast", "Europe/Belgrade",
    "Europe/Berlin", "Europe/Bratislava", "Europe/Brussels", "Europe/Bucharest",
    "Europe/Budapest", "Europe/Busingen", "Europe/Chisinau", "Europe/Copenhagen",
    "Europe/Dublin", "Europe/Gibraltar", "Europe/Guernsey", "Europe/Helsinki",
    "Europe/Isle_of_Man", "Europe/Istanbul", "Europe/Jersey", "Europe/Kaliningrad",
    "Europe/Kiev", "Europe/Kirov", "Europe/Kyiv", "Europe/Lisbon",
    "Europe/Ljubljana", "Europe/London", "Europe/Luxembourg", "Europe/Madrid",
    "Europe/Malta", "Europe/Mariehamn", "Europe/Minsk", "Europe/Monaco",
    "Europe/Moscow", "Europe/Nicosia", "Europe/Oslo", "Europe/Paris",
    "Europe/Podgorica", "Europe/Prague", "Europe/Riga", "Europe/Rome",
    "Europe/Samara", "Europe/San_Marino", "Europe/Sarajevo", "Europe/Saratov",
    "Europe/Simferopol", "Europe/Skopje", "Europe/Sofia", "Europe/Stockholm",
    "Europe/Tallinn", "Europe/Tirane", "Europe/Tiraspol", "Europe/Ulyanovsk",
    "Europe/Uzhgorod", "Europe/Vaduz", "Europe/Vatican", "Europe/Vienna",
    "Europe/Vilnius", "Europe/Volgograd", "Europe/Warsaw", "Europe/Zagreb",
    "Europe/Zaporozhye", "Europe/Zurich", "Indian/Antananarivo", "Indian/Chagos",
    "Indian/Christmas", "Indian/Cocos", "Indian/Comoro", "Indian/Kerguelen",
    "Indian/Mahe", "Indian/Maldives", "Indian/Mauritius", "Indian/Mayotte",
    "Indian/Reunion", "Pacific/Apia", "Pacific/Auckland", "Pacific/Bougainville",
    "Pacific/Chatham", "Pacific/Chuuk", "Pacific/Easter", "Pacific/Efate",
    "Pacific/Enderbury", "Pacific/Fakaofo", "Pacific/Fiji", "Pacific/Funafuti",
    "Pacific/Galapagos", "Pacific/Gambier", "Pacific/Guadalcanal", "Pacific/Guam",
    "Pacific/Honolulu", "Pacific/Johnston", "Pacific/Kanton", "Pacific/Kiritimati",
    "Pacific/Kosrae", "Pacific/Kwajalein", "Pacific/Majuro", "Pacific/Marquesas",
    "Pacific/Midway", "Pacific/Nauru", "Pacific/Niue", "Pacific/Norfolk",
    "Pacific/Noumea", "Pacific/Pago_Pago", "Pacific/Palau", "Pacific/Pitcairn",
    "Pacific/Pohnpei", "Pacific/Ponape", "Pacific/Port_Moresby", "Pacific/Rarotonga",
    "Pacific/Saipan", "Pacific/Samoa", "Pacific/Tahiti", "Pacific/Tarawa",
    "Pacific/Tongatapu", "Pacific/Truk", "Pacific/Wake", "Pacific/Wallis",
    "Pacific/Yap"
];

function _str(v) {
    if (v === undefined || v === null) return ""
    return String(v)
}

// Normalized lookup key: trim, fold separators, strip diacritics,
// collapse whitespace, lowercase.
function normalizeCity(s) {
    let t = _str(s).trim()
    if (t === "") return ""
    t = t.replace(/[_-]+/g, " ")
    try {
        if (typeof t.normalize === "function")
            t = t.normalize("NFD").replace(/[\u0300-\u036f]/g, "")
    } catch (e) {}
    t = t.replace(/\s+/g, " ").trim().toLowerCase()
    return t
}

// "time in <city>" detector, case-insensitive. "tiem" is accepted as a
// spelling of "time" so the common transposition still claims the query.
// Returns null when the query is not a time query, otherwise the raw city
// part trimmed ("" when the user typed only the keyword with nothing after).
function parseTimeQuery(query) {
    let t = _str(query).trim()
    if (t === "") return null
    if (/^(?:time|tiem)\s+in\s*$/i.test(t)) return ""
    let m = t.match(/^(?:time|tiem)\s+in\s+(.+?)\s*$/i)
    if (!m) return null
    return _str(m[1]).trim()
}

// Fixed UTC/GMT offset code, case-insensitive: "UTC+3", "utc - 5",
// "GMT+05:30", or a bare "UTC"/"GMT" for zero. Returns
// { display: "UTC+3", offsetMin: 180 } with a canonical display (uppercase
// prefix, no leading zero, minutes only when nonzero), or null when the text
// is not an offset code. Bare arithmetic ("+3", "-0500") is deliberately
// not a code: the trigger is the zone name itself, not a number the
// converter already understands.
function parseUtcOffset(text) {
    let t = _str(text).trim()
    if (t === "") return null
    let m = t.match(/^(UTC|GMT)(?:\s*([+-])\s*(\d{1,2})(?::(\d{2}))?)?$/i)
    if (!m) return null
    let sign = m[2] === "-" ? -1 : 1
    let hh = m[3] !== undefined ? parseInt(m[3], 10) : 0
    let mm = m[4] !== undefined ? parseInt(m[4], 10) : 0
    if (mm > 59) return null
    let offsetMin = sign * (hh * 60 + mm)
    if (offsetMin < -720 || offsetMin > 840) return null
    let display = m[1].toUpperCase()
    if (offsetMin !== 0) {
        display += (offsetMin < 0 ? "-" : "+") + hh
        if (mm !== 0) display += ":" + (mm < 10 ? "0" : "") + mm
    }
    return { display: display, offsetMin: offsetMin }
}

function getAllTimeZones() {
    try {
        if (typeof Intl !== "undefined" && Intl.supportedValuesOf) {
            let z = Intl.supportedValuesOf("timeZone")
            if (z && z.length > 0) return z
        }
    } catch (e) {}
    return FALLBACK_ZONES
}

// Case-insensitive city -> IANA timezone, or null.
function resolveTimezone(city) {
    let norm = normalizeCity(city)
    if (norm === "") return null
    if (Object.prototype.hasOwnProperty.call(CITY_TO_TZ, norm))
        return CITY_TO_TZ[norm]
    let zones = getAllTimeZones()
    const flat = norm.replace(/\s+/g, "")
    for (let i = 0; i < zones.length; i++) {
        let z = zones[i]
        // A full IANA zone is accepted verbatim (case-insensitively), so
        // `Europe/Berlin` cannot be mistaken for an unknown city.
        if (z.toLowerCase() === flat) return z
        let slash = z.lastIndexOf("/")
        let tail = slash >= 0 ? z.substring(slash + 1) : z
        if (normalizeCity(tail) === norm) return z
    }
    return null
}

// Display name: title-case each word ("BANGKOK" -> "Bangkok",
// "new york" -> "New York", "chicago" -> "Chicago").
function toDisplayName(cityRaw) {
    let t = _str(cityRaw).trim().replace(/\s+/g, " ")
    if (t === "") return ""
    let parts = t.split(" ")
    for (let i = 0; i < parts.length; i++) {
        let w = parts[i]
        if (w === "") continue
        let subs = w.split("-")
        for (let j = 0; j < subs.length; j++) {
            if (subs[j].length > 0)
                subs[j] = subs[j].charAt(0).toUpperCase() + subs[j].substring(1).toLowerCase()
        }
        parts[i] = subs.join("-")
    }
    return parts.join(" ")
}

// Continent (first IANA segment): "Europe" for "Europe/Madrid",
// "America" for "America/Argentina/Buenos_Aires". Pure string split.
function zoneContinent(tz) {
    let t = _str(tz)
    if (t === "") return ""
    let slash = t.indexOf("/")
    return slash < 0 ? t : t.substring(0, slash)
}

// { time: "14:32", date: "Fri, 11 Sep" } in tz, or null on failure.
// Node/test-only: needs Intl, which Quickshell's QJSEngine lacks.
function formatTimeIn(tz, now) {
    try {
        let d = (now instanceof Date) ? now : ((now === undefined || now === null) ? new Date() : new Date(now))
        if (isNaN(d.getTime())) return null
        let timeFmt = new Intl.DateTimeFormat("en-GB", {
            timeZone: tz, hour: "2-digit", minute: "2-digit", hour12: false
        })
        let dateFmt = new Intl.DateTimeFormat("en-GB", {
            timeZone: tz, weekday: "short", day: "numeric", month: "short"
        })
        return { time: timeFmt.format(d), date: dateFmt.format(d) }
    } catch (e) {
        return null
    }
}

// High-level entry: null when not a time query, otherwise
// { ok:true, city, display, timezone, time, date } or
// { ok:false, city, display, timezone, error: "empty"|"unknown"|"format" }.
// Node/test-only: needs Intl via formatTimeIn(); QML resolves the zone with
// resolveTimezone() and formats via the TZ=date process instead.
function tryTime(query, now) {
    let city = parseTimeQuery(query)
    if (city === null) return null
    if (city === "")
        return { ok: false, city: "", display: "", timezone: "", error: "empty" }
    let tz = resolveTimezone(city)
    if (!tz)
        return { ok: false, city: city, display: toDisplayName(city), timezone: "", error: "unknown" }
    let base = (now === undefined || now === null) ? new Date() : (now instanceof Date ? now : new Date(now))
    let fmt = formatTimeIn(tz, base)
    if (!fmt)
        return { ok: false, city: city, display: toDisplayName(city), timezone: tz, error: "format" }
    return { ok: true, city: city, display: toDisplayName(city), timezone: tz, time: fmt.time, date: fmt.date }
}

// Typed-time conversion: "<time> <tz>" in the user's local timezone.
// Pure string + Date arithmetic, no Intl, so it runs under Quickshell's
// QJSEngine as well as Node. Example: "7:55pm cst" (case-insensitive)
// shows the same instant in the machine's own zone.
//
// Supported time: H, HH, H:MM, HH:MM, H:MM:SS with an optional am/pm
// ("7pm", "7 pm", "7:55pm", "7:55 pm", "19:55", "19:55:00").
// Supported date (optional): YYYY-MM-DD, MM/DD, MM/DD/YYYY, "Oct 15",
// "Oct 15 2026", "15 Oct", "15 Oct 2026" (month names case-insensitive).
// Supported zone (trailing token, case-insensitive): the abbreviations
// below plus UTC/GMT offsets ("UTC+2", "GMT-05:30", "+0200", "-0500").
//
// Ambiguous abbreviations resolve to the most common meaning and are
// documented here, not guessed per query: CST is US Central (-0600, not
// China +0800), IST is India (+0530), BST is British Summer (+0100),
// GST is Gulf (+0400), AST is Atlantic (-0400). Generic ET/CT/MT/PT read
// as their standard offsets (EST/CST/MST/PST). A time with no date means
// today in the SOURCE zone, derived from `now`.
// Time engine plugin: "time in <city>" shows one clock row, a bare
// "UTC+3"/"GMT-5:30" code shows that fixed offset, and a typed time with a
// zone ("7:55pm cst", case-insensitive, plus an optional date) shows the
// same instant in the local zone. The city path resolves the zone and reads
// the live clock (api.requestTime + api.cachedTime); the fixed-offset and
// conversion paths are pure Date arithmetic (no Intl, no probe) so they
// answer synchronously, and the fixed-offset row takes its 12/24-hour dial
// from the shell's own time format. The IIFE below only adapts them. A city
// row's subtext carries the zone, its raw UTC+- offset code (cached.offset,
// date %z, e.g. "+0200" / "-0500") and the date.
(function() {
  let TZ_ABBR_OFFSETS = {
      "utc": 0, "ut": 0, "z": 0, "gmt": 0,
      "wet": 0, "west": 60,
      "bst": 60,
      "cet": 60, "cest": 120,
      "eet": 120, "eest": 180,
      "msk": 180, "trt": 180,
      "gst": 240,
      "pkt": 300, "ist": 330, "npt": 345,
      "bdt": 360,
      "ict": 420,
      "sgt": 480, "hkt": 480, "awst": 480,
      "jst": 540, "kst": 540,
      "acst": 570, "aest": 600, "acdt": 630, "aedt": 660,
      "nzst": 720, "nzdt": 780,
      "est": -300, "edt": -240,
      "cst": -360, "cdt": -300,
      "mst": -420, "mdt": -360,
      "pst": -480, "pdt": -420,
      "akst": -540, "akdt": -480,
      "hst": -600, "hdt": -540,
      "ast": -240, "adt": -180,
      "nst": -210, "ndt": -150,
      "et": -300, "ct": -360, "mt": -420, "pt": -480
  };

  let MONTH_INDEX = {
      "jan": 0, "feb": 1, "mar": 2, "apr": 3, "may": 4, "jun": 5,
      "jul": 6, "aug": 7, "sep": 8, "sept": 8, "oct": 9, "nov": 10, "dec": 11
  };

  let WD_SHORT = ["Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"];
  let MO_SHORT = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"];

  function pad2(n) {
      let v = Number(n)
      return (v < 10 ? "0" : "") + v
  }

  // Trailing zone token -> { abbr, offsetMin } or null. Case-insensitive.
  function parseTzToken(tok) {
      let t = _str(tok).trim()
      if (t === "") return null
      let low = t.toLowerCase()
      if (Object.prototype.hasOwnProperty.call(TZ_ABBR_OFFSETS, low))
          return { abbr: low.toUpperCase(), offsetMin: TZ_ABBR_OFFSETS[low] }
      let m = t.match(/^(utc|gmt|ut)\s*([+-])\s*(\d{1,2})(?::?(\d{2}))?\s*$/i)
      if (m) {
          let sign = m[2] === "-" ? -1 : 1
          let hh = parseInt(m[3], 10)
          let mm = m[4] !== undefined && m[4] !== "" ? parseInt(m[4], 10) : 0
          if (hh > 14 || mm > 59) return null
          if (hh === 14 && mm !== 0) return null
          let off = sign * (hh * 60 + mm)
          if (off < -720 || off > 840) return null
          return { abbr: m[1].toUpperCase() + (sign < 0 ? "-" : "+") + hh + (m[4] !== undefined && m[4] !== "" ? ":" + pad2(mm) : ""), offsetMin: off }
      }
      m = t.match(/^([+-])(\d{2})(\d{2})$/)
      if (m) {
          let s2 = m[1] === "-" ? -1 : 1
          let h2 = parseInt(m[2], 10)
          let m2 = parseInt(m[3], 10)
          if (h2 > 14 || m2 > 59) return null
          if (h2 === 14 && m2 !== 0) return null
          return { abbr: t, offsetMin: s2 * (h2 * 60 + m2) }
      }
      m = t.match(/^([+-])(\d{1,2})(?::(\d{2}))?$/)
      if (m) {
          let s3 = m[1] === "-" ? -1 : 1
          let h3 = parseInt(m[2], 10)
          let m3 = m[3] !== undefined ? parseInt(m[3], 10) : 0
          if (h3 > 14 || m3 > 59) return null
          if (h3 === 14 && m3 !== 0) return null
          return { abbr: t, offsetMin: s3 * (h3 * 60 + m3) }
      }
      return null
  }

  // "7:55pm", "7:55 pm", "19:55", "7pm" -> { h24, min, sec, use12, hasSec }.
  function parseTimeString(s) {
      let t = _str(s).trim()
      if (t === "") return null
      let m = t.match(/^(\d{1,2})(?::(\d{2})(?::(\d{2}))?)?\s*([ap]\s*\.?\s*m\s*\.?)?$/i)
      if (!m) return null
      let h = parseInt(m[1], 10)
      let mi = m[2] !== undefined ? parseInt(m[2], 10) : 0
      let se = m[3] !== undefined ? parseInt(m[3], 10) : 0
      let hasSec = m[3] !== undefined
      let ampmRaw = m[4] !== undefined ? _str(m[4]).replace(/[\s\.]+/g, "").toLowerCase() : ""
      let use12 = ampmRaw !== ""
      if (use12 && ampmRaw !== "am" && ampmRaw !== "pm") return null
      if (mi < 0 || mi > 59 || se < 0 || se > 59) return null
      let h24;
      if (use12) {
          if (h < 1 || h > 12) return null
          h24 = (h % 12) + (ampmRaw === "pm" ? 12 : 0)
      } else {
          if (h < 0 || h > 23) return null
          h24 = h
      }
      return { h24: h24, min: mi, sec: se, use12: use12, hasSec: hasSec }
  }

  function daysInMonth(y, m) {
      if (m === 2) return ((y % 4 === 0 && y % 100 !== 0) || y % 400 === 0) ? 29 : 28
      if (m === 4 || m === 6 || m === 9 || m === 11) return 30
      return 31
  }

  function validYMD(y, m, d) {
      if (m < 1 || m > 12 || d < 1) return false
      return d <= daysInMonth(y, m)
  }

  // Date string -> { y, m, d, hasYear } or null. defaultYear fills a
  // missing year; hasYear tells a real 2000 from the placeholder.
  function parseDateString(s, defaultYear) {
      let t = _str(s).trim().replace(/\s+/g, " ").replace(/,\s*/g, " ")
      if (t === "") return null
      let m = t.match(/^(\d{4})[\/\-](\d{1,2})[\/\-](\d{1,2})$/)
      if (m) {
          let y = parseInt(m[1], 10), mo = parseInt(m[2], 10), d = parseInt(m[3], 10)
          if (!validYMD(y, mo, d)) return null
          return { y: y, m: mo, d: d, hasYear: true }
      }
      m = t.match(/^(\d{1,2})[\/\-\.](\d{1,2})(?:[\/\-\.](\d{2,4}))?$/)
      if (m) {
          let mo2 = parseInt(m[1], 10), d2 = parseInt(m[2], 10)
          let hasY2 = m[3] !== undefined
          let y2 = hasY2 ? parseInt(m[3], 10) : defaultYear
          if (hasY2 && String(m[3]).length === 2) y2 = 2000 + y2
          if (y2 === undefined || y2 === null || isNaN(y2)) return null
          if (!validYMD(y2, mo2, d2)) {
              if (hasY2) return null
              if (!(mo2 === 2 && d2 === 29)) return null
          }
          return { y: y2, m: mo2, d: d2, hasYear: hasY2 }
      }
      m = t.match(/^([a-z]+)\s+(\d{1,2})(?:\s+(\d{2,4}))?$/i)
      if (m) {
          let key = _str(m[1]).toLowerCase()
          if (!Object.prototype.hasOwnProperty.call(MONTH_INDEX, key)) return null
          let mo3 = MONTH_INDEX[key] + 1, d3 = parseInt(m[2], 10)
          let hasY3 = m[3] !== undefined
          let y3 = hasY3 ? parseInt(m[3], 10) : defaultYear
          if (hasY3 && String(m[3]).length === 2) y3 = 2000 + y3
          if (y3 === undefined || y3 === null || isNaN(y3)) return null
          if (!validYMD(y3, mo3, d3)) {
              if (hasY3) return null
              if (!(mo3 === 2 && d3 === 29)) return null
          }
          return { y: y3, m: mo3, d: d3, hasYear: hasY3 }
      }
      m = t.match(/^(\d{1,2})\s+([a-z]+)(?:\s+(\d{2,4}))?$/i)
      if (m) {
          let d4 = parseInt(m[1], 10)
          let key4 = _str(m[2]).toLowerCase()
          if (!Object.prototype.hasOwnProperty.call(MONTH_INDEX, key4)) return null
          let mo4 = MONTH_INDEX[key4] + 1
          let hasY4 = m[3] !== undefined
          let y4 = hasY4 ? parseInt(m[3], 10) : defaultYear
          if (hasY4 && String(m[3]).length === 2) y4 = 2000 + y4
          if (y4 === undefined || y4 === null || isNaN(y4)) return null
          if (!validYMD(y4, mo4, d4)) {
              if (hasY4) return null
              if (!(mo4 === 2 && d4 === 29)) return null
          }
          return { y: y4, m: mo4, d: d4, hasYear: hasY4 }
      }
      return null
  }

  function formatOffset(offMin) {
      let sign = offMin < 0 ? "-" : "+"
      let a = offMin < 0 ? -offMin : offMin
      return sign + pad2(Math.floor(a / 60)) + pad2(a % 60)
  }

  function formatClock(h24, mi, se, use12, hasSec) {
      if (use12) {
          let h12 = h24 % 12
          if (h12 === 0) h12 = 12
          let s = h12 + ":" + pad2(mi)
          if (hasSec) s += ":" + pad2(se)
          s += h24 < 12 ? " AM" : " PM"
          return s
      }
      let t = pad2(h24) + ":" + pad2(mi)
      if (hasSec) t += ":" + pad2(se)
      return t
  }

  function formatDateShort(y, m, d, wd) {
      return WD_SHORT[wd] + ", " + d + " " + MO_SHORT[m - 1]
  }

  // Fixed offset -> the clock reading it shows, from pure Date arithmetic. A
  // fixed offset has no DST and no zone table to consult, so the plugin
  // answers this row itself instead of asking the TZ probe. Its dial is the
  // shell-wide `shell.time.format` switch - the same one the bar clock reads -
  // because a code like UTC+3 has no country whose 12/24-hour habit it could
  // borrow. The date is shaped like the probe's ("Sun 6 Dec"), not
  // formatDateShort's comma form, so a UTC row and a city row read alike.
  function offsetReading(offset, use12h) {
      let d = new Date(Date.now() + offset.offsetMin * 60000)
      let hh = d.getUTCHours()
      let mi = d.getUTCMinutes()
      let time
      if (use12h === true) {
          let h12 = hh % 12
          if (h12 === 0) h12 = 12
          time = pad2(h12) + ":" + pad2(mi) + (hh < 12 ? " AM" : " PM")
      } else {
          time = pad2(hh) + ":" + pad2(mi)
      }
      return {
          time: time,
          date: WD_SHORT[d.getUTCDay()] + " " + d.getUTCDate() + " " + MO_SHORT[d.getUTCMonth()],
          offset: formatOffset(offset.offsetMin)
      }
  }

  // Null when the query is not a conversion; otherwise
  // { time, date|null, tz } with time from parseTimeString,
  // date from parseDateString (or null) and tz from parseTzToken.
  function parseConvertQuery(query) {
      let t = _str(query).trim()
      if (t === "" || t.indexOf("\n") >= 0 || t.length > 140) return null
      if (/^time\s+in\b/i.test(t)) return null
      let toks = t.split(/\s+/)
      if (toks.length < 2) return null
      let tz = parseTzToken(toks[toks.length - 1])
      if (!tz) return null
      let rest = toks.slice(0, toks.length - 1).join(" ").trim()
      if (rest === "") return null
      let tm = parseTimeString(rest)
      if (tm) return { time: tm, date: null, dateRaw: "", tz: tz }
      let rtoks = rest.split(/\s+/)
      for (let k = 1; k < rtoks.length; k++) {
          let left = rtoks.slice(0, k).join(" ")
          let right = rtoks.slice(k).join(" ")
          let tl = parseTimeString(left)
          let dr = parseDateString(right, 2000)
          if (tl && dr) return { time: tl, date: dr, dateRaw: right, tz: tz }
          let dl = parseDateString(left, 2000)
          let tr = parseTimeString(right)
          if (dl && tr) return { time: tr, date: dl, dateRaw: left, tz: tz }
      }
      return null
  }

  function resolveMissingYear(date, dateRaw, srcOff, nowUtc) {
      // A date without a year means this year in the source zone; Feb 29
      // rolls forward to the next leap year instead of vanishing.
      if (!date || date.hasYear) return date
      let probe = new Date(nowUtc + srcOff * 60000)
      let srcYear = probe.getUTCFullYear()
      for (let y = srcYear; y < srcYear + 8; y++) {
          let real = parseDateString(dateRaw, y)
          if (real && real.m === date.m && real.d === date.d && validYMD(real.y, real.m, real.d)) return real
      }
      return null
  }

  function convertParsed(parsed, now) {
      let base = (now === undefined || now === null) ? new Date()
          : (now instanceof Date ? now : new Date(now))
      if (isNaN(base.getTime())) return null
      let nowUtc = base.getTime()
      let srcOff = parsed.tz.offsetMin
      let y, m, d
      if (parsed.date) {
          let filled = resolveMissingYear(parsed.date, parsed.dateRaw, srcOff, nowUtc)
          if (!filled) return null
          y = filled.y; m = filled.m; d = filled.d
      } else {
          let shifted = new Date(nowUtc + srcOff * 60000)
          y = shifted.getUTCFullYear()
          m = shifted.getUTCMonth() + 1
          d = shifted.getUTCDate()
      }
      if (!validYMD(y, m, d)) return null
      let utc = Date.UTC(y, m - 1, d, parsed.time.h24, parsed.time.min, parsed.time.sec)
          - srcOff * 60000
      let local = new Date(utc)
      if (isNaN(local.getTime())) return null
      let srcWd = new Date(Date.UTC(y, m - 1, d)).getUTCDay()
      let srcTime = formatClock(parsed.time.h24, parsed.time.min, parsed.time.sec, parsed.time.use12, parsed.time.hasSec)
      let localTime = formatClock(local.getHours(), local.getMinutes(), local.getSeconds(), parsed.time.use12, parsed.time.hasSec)
      let localOff = -local.getTimezoneOffset()
      return {
          utc: utc,
          src: {
              y: y, m: m, d: d, wd: srcWd,
              time: srcTime, date: formatDateShort(y, m, d, srcWd),
              abbr: parsed.tz.abbr, offsetMin: srcOff, offset: formatOffset(srcOff)
          },
          local: {
              y: local.getFullYear(), m: local.getMonth() + 1, d: local.getDate(), wd: local.getDay(),
              time: localTime, date: formatDateShort(local.getFullYear(), local.getMonth() + 1, local.getDate(), local.getDay()),
              offsetMin: localOff, offset: formatOffset(localOff)
          },
          use12: parsed.time.use12
      }
  }

  // Null when not a conversion query, otherwise
  // { ok:true, source, local, label, sub } or { ok:false, error }.
  function tryConvert(query, now) {
      let parsed = parseConvertQuery(query)
      if (!parsed) return null
      // Resolve a missing year against the source zone before converting:
      // the placeholder above only proved the month/day.
      if (parsed.date && !parsed.date.hasYear) {
          let base0 = (now === undefined || now === null) ? new Date()
              : (now instanceof Date ? now : new Date(now))
          if (isNaN(base0.getTime())) return null
          let filled = resolveMissingYear(parsed.date, parsed.dateRaw, parsed.tz.offsetMin, base0.getTime())
          if (!filled) return null
          parsed.date = filled
      }
      let c = convertParsed(parsed, now)
      if (!c) return null
      return {
          ok: true,
          query: _str(query).trim(),
          abbr: c.src.abbr,
          sourceTime: c.src.time,
          sourceDate: c.src.date,
          sourceOffset: c.src.offset,
          localTime: c.local.time,
          localDate: c.local.date,
          localOffset: c.local.offset,
          label: c.src.time + " " + c.src.abbr + " -> " + c.local.time + " local",
          sub: c.src.date + " (" + c.src.offset + ") -> " + c.local.date + " (" + c.local.offset + ")"
      }
  }

  let api = null
  VibraniumPlugin = {
    init: function(context) {
      api = context
    },
    items: function(query) {
      // STABLE UID (payload-in-place, no rebuild): this engine answers with
      // at most one mirror row, so every state - hint, invalid, pending,
      // live - files under the one mirror identity and only the payload
      // (label/sub/timeValue) changes per keystroke. This is the library's
      // single-mirror rule (see the uid contract in LauncherLib.js):
      // LauncherLib.mirrorUid("time") is this literal, spelled here
      // because plugin sources run in an eval scope with no imports.
      // Minting the uid from the resolution ("time:"+tz) made every
      // keystroke a new identity while typing, so the panel rebuilt the
      // delegate and replayed the entry animation per press instead of
      // updating the live row's bindings in place.
      const raw = _str(query).trim()
      const city = parseTimeQuery(raw)
      const icon = api.setting("shell.launcher.showIcons") !== false ? "preferences-system-time" : ""
      // A fixed offset is its own trigger: a bare "UTC+3"/"GMT-5:30" (or the
      // same after "time in") reads that offset's clock. It is pure Date
      // arithmetic - no zone table, no probe, no pending state - so the row is
      // live on the keystroke and the 10s tick keeps it fresh. The uid names
      // the canonical code, the way a city row names its zone.
      const codeText = city === "" ? "" : (city === null ? raw : city)
      const offset = codeText === "" ? null : parseUtcOffset(codeText)
      if (offset !== null) {
        const read = offsetReading(offset, api.setting("shell.time.format") === "12")
        if (read !== null) {
          const subParts = [offset.display, read.offset, read.date]
          return [{
            kind: "time",
            uid: "time:" + offset.display,
            // The zone code already leads the subtext, so the title is just
            // the clock reading rather than repeating "UTC+3 — " above it.
            label: read.time,
            sub: subParts.join(" • "),
            subParts: subParts.slice(),
            desc: "",
            icon: icon,
            timeValue: read.time,
            timeExpr: offset.display,
            timeInvalid: false,
            item: { copyValue: read.time }
          }]
        }
      }
      if (city === null) {
        // Typed-time conversion: "7:55pm cst" (case-insensitive) plus an
        // optional date. Pure Date arithmetic, so the row is synchronous.
        const conv = tryConvert(query)
        if (!conv) return []
        return [{
          kind: "time",
          uid: "time:mirror",
          label: conv.label,
          sub: conv.sub,
          desc: "",
          icon: icon,
          timeValue: conv.localTime,
          timeExpr: conv.query,
          timeInvalid: false,
          item: { copyValue: conv.localTime }
        }]
      }
      if (city === "") {
        return [{
          kind: "time",
          uid: "time:hint",
          label: "time in Madrid",
          sub: "Type a city to see its time",
          desc: "",
          icon: icon,
          timeValue: "",
          timeInvalid: true,
          item: { copyValue: "" }
        }]
      }
      const tz = resolveTimezone(city)
      if (!tz) {
        return [{
          kind: "time",
          uid: "time:invalid:" + String(city).toLowerCase(),
          label: "Unknown city '" + city + "'",
          sub: "time in Madrid",
          desc: "",
          icon: icon,
          timeValue: "",
          timeInvalid: true,
          item: { copyValue: "" }
        }]
      }
      const disp = toDisplayName(city)
      api.requestTime(tz)
      const cached = api.cachedTime(tz)
      if (!cached) {
        return [{
          kind: "time",
          uid: "time:" + tz,
          label: disp + " — …",
          sub: tz,
          desc: "",
          icon: icon,
          timeValue: "",
          timeInvalid: true,
          timePending: true,
          item: { copyValue: "" }
        }]
      }
      const code = cached.code !== "" ? " " + cached.code : ""
      // Raw UTC+- offset code (date %z, e.g. "+0200" / "-0500") in subtext.
      const offsetRaw = _str(cached.offset).trim()
      // Subtext segments separated by a bullet dot: zone, offset, date. The
      // sub line renders at Ui.tint("foreground_1", 0.55), so the middle
      // bullet inherits the same faint ink as the rest of the line.
      const subParts = [tz]
      if (offsetRaw !== "") subParts.push(offsetRaw)
      if (cached.date !== "") subParts.push(cached.date)
      return [{
        kind: "time",
        uid: "time:" + tz,
        label: disp + " — " + cached.time + code,
        sub: subParts.join(" • "),
        // Same segments, structured, for rows that render a shared Dot
        // separator between them instead of an in-string bullet.
        subParts: subParts.slice(),
        desc: "",
        icon: icon,
        timeValue: cached.time,
        timeExpr: disp,
        timeInvalid: false,
        item: { copyValue: cached.time }
      }]
    },
    activate: function(item) {
      const v = String(item && item.copyValue || "")
      if (v === "") return
      api.execDetached("printf %s " + api.shellQuote(v) + " | wl-copy")
    },
    ipc: {
      lookup: function (query) {
        const raw = String(query ?? "").trim()
        // The IPC verb also accepts a bare city or full IANA zone; the UI's
        // `time in <city>` prefix stays supported but is not required.
        let city = parseTimeQuery(raw)
        if (city === null) city = raw
        if (city === "") return null
        // A fixed UTC/GMT offset is answered from the clock directly: there
        // is no zone to ask the probe about, and the reading is synchronous.
        const offset = parseUtcOffset(city)
        if (offset !== null) {
          const read = offsetReading(offset, api.setting("shell.time.format") === "12")
          if (read === null) return { error: "not-found" }
          return {
            city: offset.display, timezone: offset.display,
            time: read.time, date: read.date, code: read.offset
          }
        }
        const tz = resolveTimezone(city)
        if (!tz) return { error: "not-found" }
        const cached = api.cachedTime(tz)
        if (!cached) {
          api.requestTime(tz)
          return { state: "accepted", timezone: tz }
        }
        return {
          city: toDisplayName(city), timezone: tz,
          time: cached.time || "", date: cached.date || "", code: cached.code || ""
        }
      },
      convert: function (query) {
        const c = tryConvert(String(query ?? ""))
        if (!c) return null
        return {
          sourceTime: c.sourceTime, sourceDate: c.sourceDate,
          sourceOffset: c.sourceOffset, localTime: c.localTime,
          localDate: c.localDate, localOffset: c.localOffset
        }
      }
    }
  }
})()
