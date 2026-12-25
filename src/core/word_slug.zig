const std = @import("std");

/// Random word slug generator for plan IDs, team names, and any
/// other user-facing identifier where memorability matters more than
/// entropy. Slugs come in two shapes:
///
///   `generateSlug()`       -> "adjective-verb-noun"  (e.g.
///                              "tawny-rowing-heron")
///   `generateShortSlug()`  -> "adjective-noun"       (e.g.
///                              "coastal-windmill")
///
/// zcode previously stored plans as `plan-{nanosecond_timestamp}.md`.
/// That guarantees uniqueness but makes `ls plans/` unreadable --
/// users can't tell "which plan was that one about the auth
/// refactor?" without opening each file. Slug filenames fix that:
/// `brisk-sailing-osprey.md` is a handle you can actually reason
/// about in conversation and in grep output.
///
/// The lists hold 220 adjectives, 104 verbs and 426 nouns, all lowercase
/// ASCII with no duplicates. That gives 9,746,880 unique three-word slugs and
/// 93,720 two-word slugs, which is plenty for a single user's plans
/// directory. Collision handling is the caller's job: callers who need
/// collision avoidance should call `generate(...)` in a small loop and
/// check file existence themselves.
///
/// Provenance: the generator (three lists, two slug shapes) was
/// originally ported from claude-code-main/src/utils/words.ts together
/// with its word lists, verbatim (219 adjectives, 109 verbs, 409 nouns),
/// and the reference's bounded retry loop in `getPlanSlug` was not
/// replicated. On 2026-12-24 the three lists were replaced with
/// original zcode lists written from a functional description of what
/// they must provide (plain English, no coined words, no personal
/// names); the slug shapes are unchanged. See PROVENANCE.md.
pub const ADJECTIVES = [_][]const u8{
    "alpine",   "amber",    "ample",    "arched",
    "ashen",    "autumn",   "azure",    "balmy",
    "bold",     "brassy",   "brave",    "brazen",
    "briny",    "brisk",    "broad",    "bronze",
    "burly",    "candid",   "careful",  "chalky",
    "chilly",   "civil",    "clear",    "cloudy",
    "coastal",  "cobalt",   "copper",   "crafty",
    "crimson",  "dappled",  "daring",   "deft",
    "dense",    "dewy",     "distant",  "dusky",
    "dusty",    "early",    "earnest",  "eastern",
    "easy",     "elder",    "emerald",  "epic",
    "even",     "exact",    "fabled",   "fair",
    "faithful", "fallow",   "famous",   "fast",
    "fearless", "fertile",  "festive",  "fiery",
    "fine",     "firm",     "flat",     "fleet",
    "flinty",   "floral",   "fluent",   "fond",
    "frank",    "free",     "fresh",    "friendly",
    "frosty",   "frugal",   "gallant",  "genial",
    "gilded",   "glad",     "glossy",   "grand",
    "granite",  "grassy",   "grateful", "gritty",
    "gusty",    "hardy",    "hasty",    "hearty",
    "helpful",  "hilly",    "hollow",   "honest",
    "hopeful",  "humid",    "icy",      "idle",
    "inky",     "ivory",    "jade",     "jovial",
    "jubilant", "just",     "kindly",   "laden",
    "late",     "leafy",    "lean",     "level",
    "light",    "lilac",    "limber",   "little",
    "lofty",    "loyal",    "lunar",    "lush",
    "mild",     "mint",     "minty",    "modest",
    "molten",   "narrow",   "nautical", "neat",
    "nimble",   "northern", "noted",    "novel",
    "oaken",    "ochre",    "odd",      "olive",
    "opal",     "open",     "orderly",  "pale",
    "pastel",   "patient",  "pebbly",   "placid",
    "plain",    "pleasant", "plucky",   "polar",
    "prime",    "pristine", "prompt",   "quick",
    "rapid",    "rare",     "ready",    "regal",
    "rich",     "rocky",    "royal",    "ruby",
    "rugged",   "rustic",   "sage",     "salty",
    "sandy",    "sapphire", "savvy",    "scarlet",
    "shady",    "shaggy",   "sharp",    "sheer",
    "sienna",   "silent",   "silver",   "simple",
    "sincere",  "sleek",    "slender",  "smoky",
    "sober",    "solar",    "solid",    "sound",
    "southern", "spare",    "spruce",   "spry",
    "stark",    "steep",    "stern",    "still",
    "stony",    "stout",    "sturdy",   "subtle",
    "sudden",   "sunlit",   "sure",     "tall",
    "tame",     "tawny",    "teal",     "thrifty",
    "tidal",    "tireless", "topaz",    "tough",
    "tropical", "true",     "umber",    "upbeat",
    "urban",    "vernal",   "violet",   "vital",
    "wary",     "watchful", "wavy",     "western",
    "wheaten",  "windy",    "wintry",   "wiry",
    "wooden",   "worthy",   "young",    "zealous",
};

pub const VERBS = [_][]const u8{
    "aiming",     "angling",   "arching",   "balancing",
    "bartering",  "boating",   "bowling",   "building",
    "camping",    "canoeing",  "carving",   "catching",
    "charting",   "climbing",  "coasting",  "collecting",
    "counting",   "cycling",   "darting",   "decorating",
    "digging",    "diving",    "drafting",  "drawing",
    "drumming",   "fencing",   "fishing",   "folding",
    "gardening",  "glazing",   "grilling",  "guiding",
    "harvesting", "hauling",   "hiding",    "hiking",
    "jogging",    "kayaking",  "knotting",  "lifting",
    "listening",  "marching",  "mending",   "molding",
    "mowing",     "packing",   "paddling",  "panning",
    "pitching",   "planting",  "polishing", "pouring",
    "pruning",    "quilting",  "racing",    "rafting",
    "rambling",   "reading",   "roasting",  "rowing",
    "rummaging",  "running",   "sailing",   "sanding",
    "scouting",   "sculpting", "sewing",    "shaping",
    "sharing",    "shoveling", "sifting",   "skating",
    "sketching",  "skiing",    "skimming",  "sledding",
    "sliding",    "sorting",   "sowing",    "stacking",
    "steering",   "stitching", "surfing",   "sweeping",
    "tapping",    "teaching",  "tending",   "throwing",
    "tidying",    "tracing",   "trekking",  "trimming",
    "tuning",     "typing",    "voyaging",  "wading",
    "walking",    "washing",   "watering",  "weeding",
    "whittling",  "winding",   "writing",   "yodeling",
};

pub const NOUNS = [_][]const u8{
    "abbey",       "accordion",  "agate",       "albatross",
    "alcove",      "alder",      "almond",      "amber",
    "antelope",    "anvil",      "apricot",     "arcade",
    "armadillo",   "aspen",      "atoll",       "attic",
    "auger",       "awl",        "axe",         "bagel",
    "bagpipe",     "bamboo",     "banjo",       "barge",
    "barley",      "barn",       "basalt",      "basil",
    "basin",       "basket",     "bassoon",     "bastion",
    "bayou",       "belfry",     "bellows",     "bench",
    "beryl",       "bevel",      "birch",       "bison",
    "bluff",       "boathouse",  "bobbin",      "bobcat",
    "bottle",      "bowl",       "bracken",     "bridge",
    "brioche",     "buffalo",    "bugle",       "bungalow",
    "butte",       "butter",     "button",      "cabin",
    "cabinet",     "cactus",     "caliper",     "camel",
    "canal",       "canoe",      "cape",        "caravan",
    "caribou",     "carpet",     "carriage",    "cashew",
    "cavern",      "cedar",      "cellar",      "cello",
    "chair",       "chalet",     "chapel",      "cheddar",
    "cheetah",     "cherry",     "chestnut",    "chisel",
    "chutney",     "cider",      "cinnamon",    "clamp",
    "clarinet",    "clementine", "cliff",       "clipper",
    "cloister",    "cobalt",     "compass",     "copper",
    "cormorant",   "cottage",    "courtyard",   "cove",
    "coyote",      "cradle",     "crank",       "croft",
    "crowbar",     "crumpet",    "currant",     "curtain",
    "cushion",     "cutter",     "cymbal",      "cypress",
    "daisy",       "dandelion",  "delta",       "depot",
    "dinghy",      "dock",       "dome",        "drawer",
    "drill",       "drum",       "dumpling",    "dune",
    "easel",       "egret",      "elm",         "envelope",
    "ermine",      "estuary",    "farmstead",   "fife",
    "fig",         "fir",        "fjord",       "flint",
    "foothill",    "fork",       "fort",        "foundry",
    "funnel",      "galleon",    "gallery",     "garage",
    "garnet",      "gatehouse",  "gazelle",     "gecko",
    "geyser",      "gimlet",     "ginger",      "glider",
    "gondola",     "gong",       "gopher",      "gorge",
    "granary",     "granite",    "granola",     "greenhouse",
    "grouse",      "guava",      "guitar",      "gulch",
    "hammer",      "hangar",     "harmonica",   "hatchet",
    "hawthorn",    "hazel",      "hazelnut",    "headland",
    "heath",       "heather",    "hemlock",     "heron",
    "hickory",     "hillock",    "hinge",       "hoe",
    "holly",       "hut",        "ibis",        "iguana",
    "inlet",       "inn",        "isthmus",     "ivy",
    "jackal",      "jade",       "jaguar",      "jar",
    "jasmine",     "jasper",     "jetty",       "jug",
    "juniper",     "kayak",      "kestrel",     "ketch",
    "kiln",        "kingfisher", "kiwi",        "knoll",
    "ladder",      "ladle",      "lamp",        "larch",
    "lathe",       "laurel",     "lavender",    "ledge",
    "lentil",      "library",    "lilac",       "lime",
    "linden",      "lizard",     "lodge",       "loft",
    "lotus",       "lute",       "lyre",        "macaroon",
    "macaw",       "magpie",     "mallet",      "mandolin",
    "maple",       "marigold",   "marimba",     "market",
    "marmot",      "marsh",      "marten",      "melon",
    "mesa",        "mica",       "mill",        "mink",
    "mint",        "mirror",     "mole",        "mongoose",
    "moor",        "moose",      "mug",         "napkin",
    "nectarine",   "needle",     "nightingale", "notebook",
    "nutmeg",      "oak",        "oatmeal",     "oboe",
    "observatory", "obsidian",   "ocarina",     "ocelot",
    "olive",       "onyx",       "opal",        "orchard",
    "orchid",      "organ",      "oriole",      "osprey",
    "oxbow",       "padlock",    "pagoda",      "panther",
    "pantry",      "papaya",     "parsnip",     "partridge",
    "pastry",      "pavilion",   "pecan",       "pencil",
    "peninsula",   "pepper",     "pheasant",    "piano",
    "piccolo",     "pickle",     "pier",        "pigeon",
    "pistachio",   "pitcher",    "plateau",     "plaza",
    "pliers",      "plover",     "poplar",      "poppy",
    "porch",       "possum",     "potato",      "prairie",
    "primrose",    "pulley",     "puma",        "quarry",
    "quartz",      "radish",     "raft",        "raisin",
    "rake",        "ranch",      "rapids",      "rasp",
    "ravine",      "ravioli",    "redwood",     "reindeer",
    "rhubarb",     "ribbon",     "ridge",       "risotto",
    "rooster",     "rotunda",    "rowan",       "ruby",
    "rug",         "ruler",      "saddle",      "saffron",
    "sage",        "sandpiper",  "sapphire",    "satchel",
    "savanna",     "saw",        "scarf",       "schoolhouse",
    "schooner",    "scythe",     "sequoia",     "sesame",
    "shed",        "shoal",      "shovel",      "shrew",
    "shutter",     "sickle",     "sieve",       "silo",
    "sitar",       "skylark",    "slate",       "sled",
    "sloop",       "sorbet",     "spade",       "spanner",
    "spatula",     "spool",      "spoon",       "spruce",
    "stable",      "starling",   "steppe",      "stoat",
    "stool",       "stork",      "strait",      "strudel",
    "studio",      "suitcase",   "swamp",       "sycamore",
    "tambourine",  "tangerine",  "tapir",       "tarn",
    "tern",        "terrace",    "thermos",     "thistle",
    "thrush",      "thyme",      "toad",        "toffee",
    "tollbooth",   "tongs",      "topaz",       "tram",
    "tray",        "trolley",    "trombone",    "trowel",
    "trumpet",     "trunk",      "tuba",        "tundra",
    "turnip",      "ukulele",    "upland",      "vanilla",
    "vase",        "vineyard",   "viola",       "violet",
    "violin",      "vise",       "vole",        "wagon",
    "wallet",      "walnut",     "warbler",     "warehouse",
    "weasel",      "wedge",      "wetland",     "wharf",
    "wheelbarrow", "whetstone",  "whisk",       "winch",
    "windmill",    "woodpecker", "workshop",    "wrench",
    "xylophone",   "yacht",      "yak",         "yew",
    "zinc",        "zither",
};

/// Generate a three-word slug of the form "adjective-verb-noun" into
/// a caller-provided buffer. Returns a slice of the buffer with the
/// rendered slug. The caller owns the buffer; typical usage allocates
/// 96 bytes on the stack which comfortably fits any combination from
/// the three word lists.
///
/// `random` is a `std.Random` instance (not an allocator). The
/// reference uses `crypto.randomBytes`; zcode callers should pass
/// `std.crypto.random` or a seeded PRNG for tests.
pub fn generateSlug(random: std.Random, buf: []u8) []const u8 {
    const adj = pickRandom(random, ADJECTIVES[0..]);
    const verb = pickRandom(random, VERBS[0..]);
    const noun = pickRandom(random, NOUNS[0..]);
    return std.fmt.bufPrint(buf, "{s}-{s}-{s}", .{ adj, verb, noun }) catch adj;
}

/// Generate a two-word slug of the form "adjective-noun" into a
/// caller-provided buffer. Used for short-form identifiers where the
/// verb adds more noise than signal (e.g. remote-control session
/// titles). Reference name: `generateShortWordSlug`.
pub fn generateShortSlug(random: std.Random, buf: []u8) []const u8 {
    const adj = pickRandom(random, ADJECTIVES[0..]);
    const noun = pickRandom(random, NOUNS[0..]);
    return std.fmt.bufPrint(buf, "{s}-{s}", .{ adj, noun }) catch adj;
}

/// Allocating variant of `generateSlug`. Hands back an owned slice
/// the caller must free. Convenient for call sites that are already
/// allocating other pieces of a pathname.
pub fn generateSlugAlloc(allocator: std.mem.Allocator, random: std.Random) ![]u8 {
    const adj = pickRandom(random, ADJECTIVES[0..]);
    const verb = pickRandom(random, VERBS[0..]);
    const noun = pickRandom(random, NOUNS[0..]);
    return std.fmt.allocPrint(allocator, "{s}-{s}-{s}", .{ adj, verb, noun });
}

/// Allocating variant of `generateShortSlug`.
pub fn generateShortSlugAlloc(allocator: std.mem.Allocator, random: std.Random) ![]u8 {
    const adj = pickRandom(random, ADJECTIVES[0..]);
    const noun = pickRandom(random, NOUNS[0..]);
    return std.fmt.allocPrint(allocator, "{s}-{s}", .{ adj, noun });
}

fn pickRandom(random: std.Random, list: []const []const u8) []const u8 {
    if (list.len == 0) return "";
    const idx = random.uintLessThan(usize, list.len);
    return list[idx];
}

const testing = std.testing;

test "ADJECTIVES / VERBS / NOUNS word lists are non-empty" {
    try testing.expect(ADJECTIVES.len > 100);
    try testing.expect(VERBS.len > 50);
    try testing.expect(NOUNS.len > 200);
}

test "ADJECTIVES / VERBS / NOUNS keep their full size and hold no duplicates" {
    // Pins the list sizes so an accidental truncation shows up, and checks
    // that no word appears twice in a list (a duplicate skews the pick).
    try testing.expectEqual(@as(usize, 220), ADJECTIVES.len);
    try testing.expectEqual(@as(usize, 104), VERBS.len);
    try testing.expectEqual(@as(usize, 426), NOUNS.len);
    const lists: []const []const []const u8 = &.{ ADJECTIVES[0..], VERBS[0..], NOUNS[0..] };
    for (lists) |list| {
        for (list, 0..) |word, i| {
            for (list[i + 1 ..]) |other| try testing.expect(!std.mem.eql(u8, word, other));
        }
    }
}

test "ADJECTIVES / VERBS / NOUNS entries are lowercase ASCII kebab tokens" {
    const lists: []const []const []const u8 = &.{ ADJECTIVES[0..], VERBS[0..], NOUNS[0..] };
    for (lists) |list| {
        for (list) |word| {
            try testing.expect(word.len > 0);
            for (word) |ch| {
                // Lowercase ASCII only; guard against typos
                // that would break downstream filename assumptions.
                try testing.expect(ch >= 'a' and ch <= 'z');
            }
        }
    }
}

test "generateSlug fills buffer with adjective-verb-noun form" {
    var prng = std.Random.DefaultPrng.init(42);
    var buf: [96]u8 = undefined;
    const slug = generateSlug(prng.random(), &buf);
    try testing.expect(slug.len > 0);

    // Exactly two dashes and no other separators
    var dash_count: usize = 0;
    for (slug) |ch| {
        if (ch == '-') dash_count += 1;
    }
    try testing.expectEqual(@as(usize, 2), dash_count);

    // Every character is lowercase or dash
    for (slug) |ch| {
        try testing.expect(ch == '-' or (ch >= 'a' and ch <= 'z'));
    }
}

test "generateShortSlug fills buffer with adjective-noun form" {
    var prng = std.Random.DefaultPrng.init(7);
    var buf: [96]u8 = undefined;
    const slug = generateShortSlug(prng.random(), &buf);

    var dash_count: usize = 0;
    for (slug) |ch| {
        if (ch == '-') dash_count += 1;
    }
    try testing.expectEqual(@as(usize, 1), dash_count);
}

test "generateSlug produces different outputs across seeds" {
    var prng_a = std.Random.DefaultPrng.init(1);
    var prng_b = std.Random.DefaultPrng.init(2);
    var buf_a: [96]u8 = undefined;
    var buf_b: [96]u8 = undefined;
    const slug_a = generateSlug(prng_a.random(), &buf_a);
    const slug_b = generateSlug(prng_b.random(), &buf_b);
    try testing.expect(!std.mem.eql(u8, slug_a, slug_b));
}

test "generateSlugAlloc returns owned slice" {
    var prng = std.Random.DefaultPrng.init(99);
    const slug = try generateSlugAlloc(testing.allocator, prng.random());
    defer testing.allocator.free(slug);
    try testing.expect(slug.len > 0);

    var dash_count: usize = 0;
    for (slug) |ch| {
        if (ch == '-') dash_count += 1;
    }
    try testing.expectEqual(@as(usize, 2), dash_count);
}

test "generateShortSlugAlloc returns owned slice" {
    var prng = std.Random.DefaultPrng.init(17);
    const slug = try generateShortSlugAlloc(testing.allocator, prng.random());
    defer testing.allocator.free(slug);

    var dash_count: usize = 0;
    for (slug) |ch| {
        if (ch == '-') dash_count += 1;
    }
    try testing.expectEqual(@as(usize, 1), dash_count);
}
