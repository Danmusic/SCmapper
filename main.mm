#import <Cocoa/Cocoa.h>
#include <string>
#include <vector>
#include <map>
#include <cmath>
#include <cstdlib>
#include <sstream>
#include <cstdio>
#include <cctype>
#include <algorithm>

#include "public.sdk/source/vst/hosting/module.h"
#include "public.sdk/source/vst/hosting/hostclasses.h"
#include "pluginterfaces/base/ipluginbase.h"
#include "pluginterfaces/vst/ivstcomponent.h"
#include "pluginterfaces/vst/ivsteditcontroller.h"
#include "pluginterfaces/vst/ivstmessage.h"
#include "pluginterfaces/gui/iplugview.h"
#include "pluginterfaces/vst/ivstaudioprocessor.h"
#include "pluginterfaces/vst/ivstprocesscontext.h"
#include <thread>
#include <pthread.h>
#include <pthread/qos.h>
#include <chrono>
#include <functional>
#include <memory>
#include <atomic>

// PreSonus IGainReductionInfo (PreSonus Plug-In Extension, public domain)
namespace Presonus {
struct IGainReductionInfo : Steinberg::FUnknown {
    virtual double PLUGIN_API getGainReductionValueInDb () = 0;
};
}

// Set to true if read-only parameters (meters) should NOT be listed under "parameters"
static const bool kExcludeMetersFromParameters = false;
// Set to true to also list read-only parameters under "meters"
static const bool kIncludeReadOnlyMeters = false;

static Steinberg::Vst::HostApplication gHost;
static const char* kGainReductionMeterName = "Gain Reduction";

// ---------- Data model ----------

// A line from an opened .json that the app has no field for: kept hidden and written back in place.
// 'after' = the last known key that stood before it in the file ("" = it stood first).
struct Extra { std::string key; std::string raw; std::string after; };

struct Param { long long id; unsigned long long paramId; std::string name; double value;
               int guiQuantization = 0;          // 0 = not set, otherwise 2..15
               std::vector<Extra> extras;
               std::string displayName; std::string knobMode; std::string mapsTo;
               std::string setValueForDisplay;   // "" = not set, otherwise a number from 0.0 to 1.0 with one decimal
               bool hasMin = false, hasMax = false; double minValue = 0, maxValue = 0;
               // fields that are missing in an opened file (the file still opens; the cells are yellow and saving waits until they are filled in)
               bool missId = false, missParamId = false, missName = false, missValue = false;
               int rawIndex = -1; };                         // place in the file's "parameters" list (for messages)
struct Meter { long long id; std::string name; std::vector<Extra> extras; bool useMapsTo = false; };
// The extra parameter added by the FakeThreshold checkbox (always the last id; id is calculated when saving)
static Param makeFakeParam() {
    Param f;
    f.id = 0; f.paramId = 0;
    f.name = "FakeThreshold";
    f.value = 0.5;
    f.hasMin = true; f.minValue = 0.0;
    f.hasMax = true; f.maxValue = 1.0;
    return f;
}

// Parameter types as read from the plugin (paramId -> text). Only shown, never saved. Empty when a .json was opened.
static std::map<unsigned long long, std::string> gParamType;
static std::string paramTypeText(int32_t stepCount, int32_t flags) {
    if (flags & (1 << 16)) return "Bypass (Toggle)";   // kIsBypass
    if (flags & (1 << 15)) return "Program change";   // kIsProgramChange
    if (flags & (1 << 3)) return "List (" + std::to_string(stepCount + 1) + " items)";   // kIsList
    if (stepCount <= 0) return "Float";
    if (stepCount == 1) return "Toggle";
    return "Discrete (" + std::to_string(stepCount + 1) + " values)";
}

struct Entry {
    std::string mapName = "DefaultEQ";
    std::string mapType = "SSX_TYPE_CONSOLE1_EQUALIZER";
    std::string pluginId;
    std::string pluginName;   // .vst3 file name without extension
    std::string displayName;  // the plugin's own name
    std::string displayNameShort;
    std::string autoMakeup;               // "" = not set, otherwise "0", "0.25", "0.5", "0.75" or "1"
    std::string collectionId;             // only the user's part; SSX_COLLECTION_CONSOLE1_ is added when saving
    bool estimateDisplayCurves = false;
    bool estimateGrMeter = false;         // only possible with mapType Comp
    std::string defaultDisplayName;   // what an empty displayName field goes back to
    bool hasIdLimit = false;          // "last id": ids above idLimit are hidden and not written
    long long idLimit = 0;
    std::string vendor;       // shown in the GUI only, not written to the JSON file
    std::vector<Param> params;
    std::vector<Meter> meters;
    std::vector<Extra> extras;   // unknown lines on the map level
    bool fakeThreshold = false;  // FakeThreshold checkbox: externalThreshold line + a virtual last parameter
    Param fake = makeFakeParam();
};

static std::vector<Extra> gTopExtras;   // unknown lines at the top level of an opened file

// ---------- Helpers ----------

// Console 1 shows this many characters of a displayName; a longer name is allowed but is cut off there.
static const NSUInteger kMaxDisplayNameChars = 13;
static const char* kKnobModes[] = {
    "KNOB_MODE_BIPOLAR", "KNOB_MODE_REVERSED", "KNOB_MODE_SINGLE",
    "KNOB_MODE_SPREAD", "KNOB_MODE_SPREAD_REVERSED"
};
static const NSInteger kKnobModeCount = 5;

static const char* kMapTypes[] = {
    "SSX_TYPE_CONSOLE1_PRE_AMP", "SSX_TYPE_CONSOLE1_FILTER", "SSX_TYPE_CONSOLE1_SHAPE",
    "SSX_TYPE_CONSOLE1_EQUALIZER", "SSX_TYPE_CONSOLE1_COMPRESSOR", "SSX_TYPE_CONSOLE1_DRIVE"
};
// meters can only be edited for Comp and Shape; the checked meter gets "mapsTo"
static std::string meterMapsToValue(const Entry& e) {
    if (e.mapType == "SSX_TYPE_CONSOLE1_COMPRESSOR") return "COMP_MeterReduction";
    if (e.mapType == "SSX_TYPE_CONSOLE1_SHAPE") return "SHAPE_MeterReduction";
    return "";
}
static const NSInteger kMapTypeCount = 6;
static const NSInteger kDefaultMapTypeIndex = 3;   // EQ

static NSArray* mapTypeTitles() {
    return @[@"Pre", @"Filter", @"Shape", @"EQ", @"Comp", @"Drive"];
}

static const char* const kMapsToFilter[] = {
    "IN_Low_Cut", "IN_High_Cut", "",
    "IN_Low_Cut_Shift", "IN_High_Cut_Shift"
};
static const char* const kMapsToShape[] = {
    "SHAPE_Gate", "SHAPE_GateRelease", "SHAPE_Sustain", "SHAPE_Punch", "",
    "SHAPE_HardGate", "SHAPE_GateRelease_Shift", "SHAPE_Sustain_Shift", "SHAPE_Punch_Shift"
};
static const char* const kMapsToEQ[] = {
    "EQ_LF_Q", "EQ_LF_Freq", "EQ_LF_Gain", "",
    "EQ_LMF_Q", "EQ_LMF_Freq", "EQ_LMF_Gain", "",
    "EQ_HMF_Q", "EQ_HMF_Freq", "EQ_HMF_Gain", "",
    "EQ_HF_Q", "EQ_HF_Freq", "EQ_HF_Gain", "",
    "EQ_LF_Q_Shift", "EQ_LF_Freq_Shift", "EQ_LF_Gain_Shift", "",
    "EQ_LMF_Q_Shift", "EQ_LMF_Freq_Shift", "EQ_LMF_Gain_Shift", "",
    "EQ_HMF_Q_Shift", "EQ_HMF_Freq_Shift", "EQ_HMF_Gain_Shift", "",
    "EQ_HF_Q_Shift", "EQ_HF_Freq_Shift", "EQ_HF_Gain_Shift", "",
    "EQ_LF_Type", "EQ_HF_Type"
};
static const char* const kMapsToComp[] = {
    "COMP_Ratio", "COMP_Threshold", "COMP_Attack", "COMP_Release", "",
    "COMP_Ratio_Shift", "COMP_Attack_Shift"
};
static const char* const kMapsToDrive[] = {
    "OUT_Drive", "OUT_Drive_Character", "",
    "OUT_Drive_Shift", "OUT_Drive_Character_Shift"
};

template <size_t N>
static std::vector<std::string> makeList(const char* const (&a)[N]) {
    return std::vector<std::string>(a, a + N);
}

// The mapsTo choices for a mapType (same order as kMapTypes: Pre, Filter, Shape, EQ, Comp, Drive).
// An empty string in the list means a gap between two groups.
static const std::vector<std::string>& mapsToItems(NSInteger typeIndex) {
    static const std::vector<std::vector<std::string>> lists = {
        std::vector<std::string>(),          // Pre: empty list
        makeList(kMapsToFilter),
        makeList(kMapsToShape),
        makeList(kMapsToEQ),
        makeList(kMapsToComp),
        makeList(kMapsToDrive)
    };
    static const std::vector<std::string> none;
    if (typeIndex < 0 || typeIndex >= (NSInteger)lists.size()) return none;
    return lists[(size_t)typeIndex];
}

static const char* const kAutoMakeupValues[] = { "0", "0.25", "0.5", "0.75", "1" };
static const NSInteger kAutoMakeupCount = 5;
static const char* const kSetValueForDisplayValues[] = { "0.0", "1.0" };
static const NSInteger kSetValueForDisplayCount = 2;
// Which of id, paramId, name, value are missing (text, "" = nothing is missing). A SCMap... file may leave out paramId.
static std::string missingFieldsText(const Param& p, bool noParamIdOk) {
    std::string miss;
    if (p.missId) miss += "id, ";
    if (p.missParamId && !noParamIdOk) miss += "paramId, ";
    if (p.missName) miss += "name, ";
    if (p.missValue) miss += "value, ";
    if (!miss.empty()) miss.erase(miss.size() - 2);
    return miss;
}
static bool setValueForDisplayInvalid(const std::string& v) {      // empty, or a number from 0.0 to 1.0 with at most one decimal
    if (v.empty()) return false;
    const char* b = v.c_str();
    if (!((b[0] >= '0' && b[0] <= '9') || b[0] == '.')) return true;      // a text, true, null ...
    char* e = nullptr;
    const double d = strtod(b, &e);
    if (e == b || *e != '\0') return true;
    if (d < 0.0 || d > 1.0) return true;
    const size_t dot = v.find('.');
    return dot != std::string::npos && v.size() - dot - 1 > 1;            // 0.25 has two decimals: not allowed
}
static const char* const kCollectionPrefix = "SSX_COLLECTION_CONSOLE1_";
static const NSInteger kCompMapTypeIndex = 4;   // Comp in kMapTypes

// collectionId: no spaces and all capitals
static NSString* normalizeCollectionId(NSString* s) {
    NSString* t = [[s componentsSeparatedByCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]]
                      componentsJoinedByString:@""];
    return t.uppercaseString;
}

// The first n characters (whole characters, not half emojis etc.)
static NSString* firstChars(NSString* s, NSUInteger n) {
    __block NSUInteger count = 0, end = 0;
    [s enumerateSubstringsInRange:NSMakeRange(0, s.length)
                          options:NSStringEnumerationByComposedCharacterSequences
                       usingBlock:^(NSString* sub, NSRange r, NSRange er, BOOL* stop) {
        if (count < n) { end = NSMaxRange(r); ++count; } else { *stop = YES; }
    }];
    return [s substringToIndex:end];
}

static NSArray* knobMenuTitles() {
    return @[@"", @"BIPOLAR", @"REVERSED", @"SINGLE", @"SPREAD", @"SPREAD REVERSED"];
}

static std::string toStd(NSString* s) {
    return std::string(s.UTF8String ? s.UTF8String : "");
}

static NSUInteger charCount(NSString* s) {
    __block NSUInteger n = 0;
    [s enumerateSubstringsInRange:NSMakeRange(0, s.length)
                          options:NSStringEnumerationByComposedCharacterSequences
                       usingBlock:^(NSString* sub, NSRange r, NSRange er, BOOL* stop) { ++n; }];
    return n;
}

static std::string defaultShortName(const std::string& full) {
    NSString* ns = [NSString stringWithUTF8String:full.c_str()];
    if (!ns || ns.length == 0) return "";
    NSUInteger keep = MIN((NSUInteger)10, charCount(ns));   // the first 10 characters
    __block NSUInteger n = 0, end = 0;
    [ns enumerateSubstringsInRange:NSMakeRange(0, ns.length)
                           options:NSStringEnumerationByComposedCharacterSequences
                        usingBlock:^(NSString* sub, NSRange r, NSRange er, BOOL* stop) {
        if (n < keep) { end = NSMaxRange(r); ++n; } else { *stop = YES; }
    }];
    NSString* part = [[ns substringToIndex:end] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    return toStd(part);
}

static std::string effectiveShortName(const Entry& e) {
    if (!e.displayNameShort.empty()) return e.displayNameShort;
    return defaultShortName(e.displayName.empty() ? e.pluginName : e.displayName);
}

static long long maxParamId(const Entry& e) {
    long long m = -1;
    for (const Param& p : e.params) if (p.id > m) m = p.id;
    return m;
}

// number of parameters (from the top) that are shown and written
static size_t visibleParamCount(const Entry& e) {
    if (!e.hasIdLimit) return e.params.size();
    size_t n = 0;
    while (n < e.params.size() && e.params[n].id <= e.idLimit) ++n;
    return n;
}

static const long long kConsoleMaxId = 999;      // Console 1 reports an error for ids above this

// The external side-chain switch of a compressor/shape plugin. Reset values leaves it alone (Comp and Shape maps only), because
// the plugin's default (off) would stop it from receiving the side-chain signal that Console 1 sends.
static bool isExternalSidechainName(const std::string& n) {
    std::string l;
    for (unsigned char c : n) l += (char)tolower(c);
    return l.find("external s/c") != std::string::npos || l.find("external sidechain") != std::string::npos ||
           l.find("external side-chain") != std::string::npos || l.find("external side chain") != std::string::npos;
}

// Parameters that only exist for MIDI (the host's MIDI mapping). The same rule as in C1 MIDI.
static bool isMidiHelperName(const std::string& n) {
    static const char* const prefixes[] = { "MIDI CC", "Pitch Bend", "Channel Pressure", "Aftertouch", "Poly Pressure", "Internal" };
    for (const char* pre : prefixes) { const std::string ps(pre); if (n.compare(0, ps.size(), ps) == 0) return true; }
    return false;
}
// The run of such parameters at the end of a plugin's list is left out: "last id" is set just before it.
// Ids above 999 are left out too. Returns 1 = MIDI parameters left out, 2 = cut at 999 (bits).
static int trimMidiHelpers(Entry& e) {
    int flags = 0;
    size_t i = e.params.size();
    while (i > 0 && isMidiHelperName(e.params[i - 1].name)) --i;
    if (i > 0 && i < e.params.size()) { e.hasIdLimit = true; e.idLimit = e.params[i - 1].id; flags |= 1; }
    const long long lim = e.hasIdLimit ? e.idLimit : maxParamId(e);
    if (lim > kConsoleMaxId) { e.hasIdLimit = true; e.idLimit = kConsoleMaxId; flags |= 2; }
    return flags;
}

// id of the FakeThreshold parameter = the last shown id + 1
static long long fakeThresholdId(const Entry& e) {
    size_t n = visibleParamCount(e);
    return n > 0 ? e.params[n - 1].id + 1 : 0;
}

// The parameter shown in a table row (the FakeThreshold one is the very last row), or nullptr
static Param* paramAtRow(Entry& e, NSInteger row) {
    if (row < 0) return nullptr;
    size_t vis = visibleParamCount(e);
    if ((size_t)row < vis) return &e.params[(size_t)row];
    if (e.fakeThreshold && (size_t)row == vis) return &e.fake;
    return nullptr;
}
// All parameters including the FakeThreshold one (used by the mapsTo "only once" rule)
static std::vector<const Param*> allParams(const Entry& e) {
    std::vector<const Param*> v;
    for (const Param& p : e.params) v.push_back(&p);
    if (e.fakeThreshold) v.push_back(&e.fake);
    return v;
}
static bool isFakeRow(const Entry& e, NSInteger row) {
    return e.fakeThreshold && row >= 0 && (size_t)row == visibleParamCount(e);
}

// Table filter: the table shows only some parameters; gRowMap[view row] = real row
static std::vector<NSInteger> gRowMap;
static bool gFilterOn = false;

// The same mapsTo used by more than one parameter of a map (only the shown parameters count)
static std::string duplicateMapsToText(const std::vector<Entry>& es) {
    std::string out;
    for (const Entry& e : es) {
        std::map<std::string, std::vector<long long>> use;
        const size_t vis = visibleParamCount(e);
        for (size_t i = 0; i < vis; ++i)
            if (!e.params[i].mapsTo.empty()) use[e.params[i].mapsTo].push_back(e.params[i].id);
        if (e.fakeThreshold && !e.fake.mapsTo.empty()) use[e.fake.mapsTo].push_back(fakeThresholdId(e));
        for (const auto& kv : use) {
            if (kv.second.size() < 2) continue;
            out += "Map \"" + e.mapName + "\": " + kv.first + " is used by ids ";
            for (size_t k = 0; k < kv.second.size(); ++k) out += (k ? ", " : "") + std::to_string(kv.second[k]);
            out += "\n";
        }
    }
    return out;
}

// Is this mapName used by another map than 'exceptIndex'?
static bool mapNameUsed(const std::vector<Entry>& es, const std::string& name, NSInteger exceptIndex) {
    for (size_t i = 0; i < es.size(); ++i)
        if ((NSInteger)i != exceptIndex && es[i].mapName == name) return true;
    return false;
}

// Default mapName per mapType: "DefaultPre", "DefaultFilter", "DefaultShape", "DefaultEQ", "DefaultComp", "DefaultDrive".
// A number is only added when that name is already used: "DefaultShape2", "DefaultShape3" ...
static const char* const kMapTypeNameWord[] = { "Pre", "Filter", "Shape", "EQ", "Comp", "Drive" };
static std::string defaultMapNameFor(NSInteger typeIdx) {
    if (typeIdx < 0 || typeIdx >= 6) return "Default";
    return std::string("Default") + kMapTypeNameWord[typeIdx];
}
static std::string newMapNameFor(const std::vector<Entry>& es, NSInteger typeIdx, NSInteger exceptIndex) {
    std::string base = defaultMapNameFor(typeIdx);
    if (!mapNameUsed(es, base, exceptIndex)) return base;
    for (int n = 2; n < 100000; ++n) {
        std::string c = base + std::to_string(n);
        if (!mapNameUsed(es, c, exceptIndex)) return c;
    }
    return base;
}
// Is this a name the app made itself (so it may follow a change of mapType)? "Default", "DefaultShape", "DefaultShape2" ...
static bool isAutoMapName(const std::string& name, NSInteger typeIdx) {
    std::string base = defaultMapNameFor(typeIdx);
    if (name == "Default") return true;
    if (name.compare(0, base.size(), base) != 0) return false;
    for (size_t i = base.size(); i < name.size(); ++i) if (!isdigit((unsigned char)name[i])) return false;
    return true;
}

// The displayName a map really gets (an empty one means the plugin's own name)
static std::string effectiveDisplayName(const Entry& e) { return e.displayName.empty() ? e.pluginName : e.displayName; }

// Is this displayName used by another map than 'exceptIndex'?
// Only maps with the same mapType count: other mapTypes may reuse the name.
static bool displayNameUsed(const std::vector<Entry>& es, const std::string& name, const std::string& mapType, NSInteger exceptIndex) {
    for (size_t i = 0; i < es.size(); ++i)
        if ((NSInteger)i != exceptIndex && es[i].mapType == mapType && effectiveDisplayName(es[i]) == name) return true;
    return false;
}

// displayName of a new map: "UADx 175-B" -> "UADx 175-B 2" -> "UADx 175-B 3" (the first number that is not used).
// A number that was added this way is replaced, a number that belongs to the name itself is kept.
// The number is written in parentheses: "UADx 175-B (2)". An earlier " (n)" is replaced.
static std::string uniqueDisplayName(const std::vector<Entry>& es, const std::string& from, const std::string& mapType) {
    std::string base = from;
    size_t L = from.size();
    if (L > 4 && from[L - 1] == ')') {
        size_t o = from.rfind(" (");
        if (o != std::string::npos && o + 2 < L - 1) {
            bool digits = true;
            for (size_t k = o + 2; k < L - 1; ++k) if (!isdigit((unsigned char)from[k])) digits = false;
            if (digits) {
                std::string stripped = from.substr(0, o);
                for (const Entry& e : es) if (effectiveDisplayName(e) == stripped) { base = stripped; break; }
            }
        }
    }
    if (!displayNameUsed(es, base, mapType, -1)) return base;
    for (int n = 2; n < 100000; ++n) {
        std::string c = base + " (" + std::to_string(n) + ")";
        if (!displayNameUsed(es, c, mapType, -1)) return c;
    }
    return base;
}

// ---------- Undo / redo: snapshots of all maps ----------
// SNAP_BEGIN
struct Snapshot { std::vector<Entry> entries; NSInteger cur = 0; };

static void keyAdd(std::string& k, const std::string& v) { k += v; k += '\x1f'; }
static void keyAdd(std::string& k, double v) { char b[64]; snprintf(b, sizeof b, "%.17g", v); keyAdd(k, std::string(b)); }
static void keyAdd(std::string& k, long long v) { keyAdd(k, std::to_string(v)); }
static void keyAddExtras(std::string& k, const std::vector<Extra>& ex) {
    for (const Extra& x : ex) { keyAdd(k, x.key); keyAdd(k, x.raw); keyAdd(k, x.after); }
    k += '\x1e';
}
static void keyAddParam(std::string& k, const Param& p) {
    keyAdd(k, (long long)p.id); keyAdd(k, (long long)p.paramId); keyAdd(k, p.name); keyAdd(k, p.value);
    keyAdd(k, (long long)(p.missId + 2 * p.missParamId + 4 * p.missName + 8 * p.missValue));
    keyAdd(k, (long long)p.guiQuantization); keyAdd(k, p.displayName); keyAdd(k, p.knobMode); keyAdd(k, p.mapsTo);
    keyAdd(k, p.setValueForDisplay); keyAdd(k, (long long)p.hasMin); keyAdd(k, (long long)p.hasMax);
    keyAdd(k, p.minValue); keyAdd(k, p.maxValue);
    keyAddExtras(k, p.extras);
    k += '\x1d';
}

// Everything that can be changed by the user, as one string (equal strings = nothing has changed)
static std::string stateKey(const std::vector<Entry>& es) {
    std::string k;
    for (const Entry& e : es) {
        keyAdd(k, e.mapName); keyAdd(k, e.mapType); keyAdd(k, e.pluginId); keyAdd(k, e.pluginName);
        keyAdd(k, e.displayName); keyAdd(k, e.displayNameShort); keyAdd(k, e.autoMakeup); keyAdd(k, e.collectionId);
        keyAdd(k, (long long)e.estimateDisplayCurves); keyAdd(k, (long long)e.estimateGrMeter);
        keyAdd(k, e.defaultDisplayName); keyAdd(k, (long long)e.hasIdLimit); keyAdd(k, (long long)e.idLimit);
        keyAdd(k, e.vendor); keyAdd(k, (long long)e.fakeThreshold);
        for (const Param& p : e.params) keyAddParam(k, p);
        k += '\x1c';
        keyAddParam(k, e.fake);
        for (const Meter& m : e.meters) { keyAdd(k, (long long)m.id); keyAdd(k, m.name); keyAdd(k, (long long)m.useMapsTo); keyAddExtras(k, m.extras); }
        k += '\x1c';
        keyAddExtras(k, e.extras);
        k += '\x1b';
    }
    return k;
}
// SNAP_END

static std::string dashedID(std::string h) {
    for (auto& c : h) c = (char)toupper((unsigned char)c);
    if (h.size() != 32) return h;
    return "{" + h.substr(0, 8) + "-" + h.substr(8, 4) + "-" + h.substr(12, 4) + "-" +
           h.substr(16, 4) + "-" + h.substr(20) + "}";
}

static std::string utf8(const Steinberg::Vst::TChar* s) {
    size_t n = 0;
    while (n < 128 && s[n]) ++n;
    NSString* ns = [NSString stringWithCharacters:(const unichar*)s length:n];
    return ns ? std::string(ns.UTF8String) : std::string();
}

static std::string esc(const std::string& s) {
    std::string o;
    for (unsigned char c : s) {
        switch (c) {
            case '"':  o += "\\\""; break;
            case '\\': o += "\\\\"; break;
            case '\n': o += "\\n";  break;
            case '\r': o += "\\r";  break;
            case '\t': o += "\\t";  break;
            default:
                if (c < 0x20) { char b[8]; snprintf(b, sizeof b, "\\u%04x", c); o += b; }
                else o += (char)c;
        }
    }
    return o;
}

static std::string num(double v) {
    char b[64];
    snprintf(b, sizeof b, "%.6f", v);
    std::string s = b;
    while (s.size() > 1 && s.back() == '0' && s[s.size() - 2] != '.') s.pop_back();
    return s;
}

static NSString* asEscape(NSString* s) {
    s = [s stringByReplacingOccurrencesOfString:@"\\" withString:@"\\\\"];
    s = [s stringByReplacingOccurrencesOfString:@"\"" withString:@"\\\""];
    return s;
}

static NSString* desktopPath() {
    return NSSearchPathForDirectoriesInDomains(NSDesktopDirectory, NSUserDomainMask, YES).firstObject;
}

// VST3SCMap_<pluginName>_Alt.json
// The folder for "Save to SCMaps folder" (made if it does not exist). nil = it could not be made.
static NSString* scMapsFolder() {
    NSString* dir = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Application Support/Softube/SCMaps"];
    NSError* err = nil;
    if (![[NSFileManager defaultManager] createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:&err]) return nil;
    return dir;
}

// With the vendor in front: VST3SCMap_<vendor>_<pluginName>_Alt.json (no vendor part when the vendor is unknown or the name already starts with it)
static NSString* fileSafePart(const std::string& text) {
    NSString* t = [NSString stringWithUTF8String:text.c_str()];
    if (!t) return @"";
    NSCharacterSet* bad = [[NSCharacterSet alphanumericCharacterSet] invertedSet];
    NSMutableArray* words = [NSMutableArray array];
    for (NSString* w in [t componentsSeparatedByCharactersInSet:bad]) if (w.length > 0) [words addObject:w];
    return [words componentsJoinedByString:@"_"];
}
static NSString* defaultFileNameFor(const std::string& vendor, const std::string& pluginName) {
    NSString* name = fileSafePart(pluginName);
    if (name.length == 0) name = @"Plugin";
    NSString* ven = fileSafePart(vendor);
    if (ven.length > 0 && ![name.lowercaseString hasPrefix:ven.lowercaseString])
        name = [NSString stringWithFormat:@"%@_%@", ven, name];
    return [NSString stringWithFormat:@"VST3SCMap_%@_Alt.json", name];
}

// Value rule: number from 0 to 1, max 6 decimals. ',' is accepted as decimal separator.
static bool parseValue(NSString* input, double& out) {
    NSString* s = [input stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    s = [s stringByReplacingOccurrencesOfString:@"," withString:@"."];
    NSRegularExpression* re = [NSRegularExpression
        regularExpressionWithPattern:@"^(0(\\.[0-9]{1,6})?|1(\\.0{1,6})?|\\.[0-9]{1,6})$"
                             options:0 error:nil];
    if ([re numberOfMatchesInString:s options:0 range:NSMakeRange(0, s.length)] != 1) return false;
    out = s.doubleValue;
    return true;
}

// ---------- Order-preserving scan of JSON text (to keep unknown lines in place) ----------
// SCAN_BEGIN
static void jsSkipWs(const std::string& s, size_t& i) { while (i < s.size() && isspace((unsigned char)s[i])) ++i; }

static bool jsSkipString(const std::string& s, size_t& i) {
    if (i >= s.size() || s[i] != '"') return false;
    ++i;
    while (i < s.size()) {
        char c = s[i];
        if (c == '\\') { i += 2; continue; }
        if (c == '"') { ++i; return true; }
        ++i;
    }
    return false;
}

static bool jsSkipValue(const std::string& s, size_t& i) {
    jsSkipWs(s, i);
    if (i >= s.size()) return false;
    char c = s[i];
    if (c == '"') return jsSkipString(s, i);
    if (c == '{' || c == '[') {
        const bool isObj = (c == '{');
        const char close = isObj ? '}' : ']';
        ++i;
        jsSkipWs(s, i);
        if (i < s.size() && s[i] == close) { ++i; return true; }
        while (i < s.size()) {
            jsSkipWs(s, i);
            if (isObj) {
                if (!jsSkipString(s, i)) return false;
                jsSkipWs(s, i);
                if (i >= s.size() || s[i] != ':') return false;
                ++i;
            }
            if (!jsSkipValue(s, i)) return false;
            jsSkipWs(s, i);
            if (i >= s.size()) return false;
            if (s[i] == ',') { ++i; continue; }
            if (s[i] == close) { ++i; return true; }
            return false;
        }
        return false;
    }
    size_t st = i;
    while (i < s.size()) {
        char d = s[i];
        if (d == ',' || d == ']' || d == '}' || isspace((unsigned char)d)) break;
        ++i;
    }
    return i > st;
}

// Removes whitespace outside strings
static std::string jsCompact(const std::string& raw) {
    std::string o;
    bool inStr = false;
    for (size_t i = 0; i < raw.size(); ++i) {
        char c = raw[i];
        if (inStr) {
            o += c;
            if (c == '\\' && i + 1 < raw.size()) { o += raw[++i]; }
            else if (c == '"') inStr = false;
        } else if (c == '"') { inStr = true; o += c; }
        else if (!isspace((unsigned char)c)) o += c;
    }
    return o;
}

struct JsMember { std::string key; std::string raw; };

static bool jsMembers(const std::string& s, std::vector<JsMember>& out) {
    out.clear();
    size_t i = 0;
    if (s.size() >= 3 && (unsigned char)s[0] == 0xEF && (unsigned char)s[1] == 0xBB && (unsigned char)s[2] == 0xBF) i = 3;
    jsSkipWs(s, i);
    if (i >= s.size() || s[i] != '{') return false;
    ++i;
    jsSkipWs(s, i);
    if (i < s.size() && s[i] == '}') return true;
    while (i < s.size()) {
        jsSkipWs(s, i);
        size_t ks = i;
        if (!jsSkipString(s, i)) return false;
        JsMember m;
        m.key = s.substr(ks + 1, i - ks - 2);
        jsSkipWs(s, i);
        if (i >= s.size() || s[i] != ':') return false;
        ++i;
        jsSkipWs(s, i);
        size_t vs = i;
        if (!jsSkipValue(s, i)) return false;
        m.raw = jsCompact(s.substr(vs, i - vs));
        out.push_back(m);
        jsSkipWs(s, i);
        if (i >= s.size()) return false;
        if (s[i] == ',') { ++i; continue; }
        if (s[i] == '}') return true;
        return false;
    }
    return false;
}

static bool jsElements(const std::string& s, std::vector<std::string>& out) {
    out.clear();
    size_t i = 0;
    jsSkipWs(s, i);
    if (i >= s.size() || s[i] != '[') return false;
    ++i;
    jsSkipWs(s, i);
    if (i < s.size() && s[i] == ']') return true;
    while (i < s.size()) {
        jsSkipWs(s, i);
        size_t vs = i;
        if (!jsSkipValue(s, i)) return false;
        out.push_back(s.substr(vs, i - vs));
        jsSkipWs(s, i);
        if (i >= s.size()) return false;
        if (s[i] == ',') { ++i; continue; }
        if (s[i] == ']') return true;
        return false;
    }
    return false;
}

// Every member whose key is not in 'known' becomes an Extra, remembering the last known key before it.
static std::vector<Extra> collectExtras(const std::vector<JsMember>& mem, const std::vector<std::string>& known) {
    std::vector<Extra> out;
    std::string last;
    for (const JsMember& m : mem) {
        if (std::find(known.begin(), known.end(), m.key) != known.end()) { last = m.key; continue; }
        Extra x; x.key = m.key; x.raw = m.raw; x.after = last;
        out.push_back(x);
    }
    return out;
}

// guiQuantization must be a whole number 2..15
static bool jsValidGuiQ(const std::string& raw, int& v) {
    if (raw.empty() || raw.size() > 2) return false;
    for (char c : raw) if (c < '0' || c > '9') return false;
    v = atoi(raw.c_str());
    return v >= 2 && v <= 15;
}
// SCAN_END

// ---------- JSON writing (fixed layout, 1 space per level) ----------

typedef std::vector<std::pair<std::string, std::string>> Items;   // key, text of the member (without indentation)

// Joins the members of one object with ",\n". Unknown lines (extras) go after the known key they stood after.
// If that key is not written any more: under a parameter/meter they go last; if fallbackBefore is given
// (the map level) they go just before that key.
static std::string joinMembers(const std::string& indent, const Items& items,
                               const std::vector<Extra>& extras, const std::string& fallbackBefore) {
    std::vector<std::string> lines;
    auto addExtra = [&](const Extra& x) { lines.push_back(indent + "\"" + x.key + "\": " + x.raw); };
    auto have = [&](const std::string& k) {
        for (const auto& it : items) if (it.first == k) return true;
        return false;
    };
    for (const Extra& x : extras) if (x.after.empty()) addExtra(x);
    bool orphansDone = false;
    auto addOrphans = [&]() {
        if (orphansDone) return;
        orphansDone = true;
        for (const Extra& x : extras) if (!x.after.empty() && !have(x.after)) addExtra(x);
    };
    for (const auto& it : items) {
        if (!fallbackBefore.empty() && it.first == fallbackBefore) addOrphans();
        lines.push_back(indent + it.second);
        for (const Extra& x : extras) if (x.after == it.first) addExtra(x);
    }
    addOrphans();
    std::string out;
    for (size_t i = 0; i < lines.size(); ++i) { if (i) out += ",\n"; out += lines[i]; }
    return out;
}

static std::string serializeEntry(const Entry& e) {
    Items top;
    top.push_back({"mapName", "\"mapName\": \"" + esc(e.mapName.empty() ? std::string("Default") : e.mapName) + "\""});
    top.push_back({"mapType", "\"mapType\": \"" + esc(e.mapType.empty() ? std::string("SSX_TYPE_CONSOLE1_EQUALIZER") : e.mapType) + "\""});
    top.push_back({"pluginId", "\"pluginId\": \"" + esc(e.pluginId) + "\""});
    top.push_back({"pluginName", "\"pluginName\": \"" + esc(e.pluginName) + "\""});
    top.push_back({"displayName", "\"displayName\": \"" + esc(e.displayName.empty() ? e.pluginName : e.displayName) + "\""});
    top.push_back({"displayNameShort", "\"displayNameShort\": \"" + esc(effectiveShortName(e)) + "\""});
    if (!e.autoMakeup.empty()) top.push_back({"autoMakeup", "\"autoMakeup\": " + e.autoMakeup});
    if (e.fakeThreshold) top.push_back({"externalThreshold", "\"externalThreshold\": 1.0"});
    if (!e.collectionId.empty()) top.push_back({"collectionId", "\"collectionId\": \"" + esc(std::string(kCollectionPrefix) + e.collectionId) + "\""});
    if (e.estimateDisplayCurves) top.push_back({"estimateDisplayCurves", "\"estimateDisplayCurves\": true"});
    if (e.estimateGrMeter && e.mapType == "SSX_TYPE_CONSOLE1_COMPRESSOR") top.push_back({"estimateGrMeter", "\"estimateGrMeter\": true"});

    std::string pt = "\"parameters\": [";
    const size_t visibleCount = visibleParamCount(e);
    for (size_t i = 0; i < visibleCount; ++i) {
        const Param& p = e.params[i];
        Items it;
        it.push_back({"id", "\"id\": " + std::to_string(p.id)});
        if (!p.missParamId) it.push_back({"paramId", "\"paramId\": " + std::to_string(p.paramId)});
        it.push_back({"name", "\"name\": \"" + esc(p.name) + "\""});
        if (!p.mapsTo.empty()) it.push_back({"mapsTo", "\"mapsTo\": \"" + esc(p.mapsTo) + "\""});
        it.push_back({"value", "\"value\": " + num(p.value)});
        if (p.hasMin) it.push_back({"minValue", "\"minValue\": " + num(p.minValue)});
        if (p.hasMax) it.push_back({"maxValue", "\"maxValue\": " + num(p.maxValue)});
        if (!p.displayName.empty()) it.push_back({"displayName", "\"displayName\": \"" + esc(p.displayName) + "\""});
        if (!p.knobMode.empty()) it.push_back({"knobMode", "\"knobMode\": \"" + esc(p.knobMode) + "\""});
        if (p.guiQuantization >= 2 && p.guiQuantization <= 15) it.push_back({"guiQuantization", "\"guiQuantization\": " + std::to_string(p.guiQuantization)});
        if (!p.setValueForDisplay.empty()) it.push_back({"setValueForDisplay", "\"setValueForDisplay\": " + p.setValueForDisplay});
        pt += (i ? ",\n" : "\n");
        pt += "    {\n" + joinMembers("     ", it, p.extras, "") + "\n    }";
    }
    if (e.fakeThreshold) {
        Items it;
        it.push_back({"id", "\"id\": " + std::to_string(fakeThresholdId(e))});
        it.push_back({"name", "\"name\": \"FakeThreshold\""});
        if (!e.fake.mapsTo.empty()) it.push_back({"mapsTo", "\"mapsTo\": \"" + esc(e.fake.mapsTo) + "\""});
        it.push_back({"value", "\"value\": " + num(e.fake.value)});
        it.push_back({"minValue", "\"minValue\": " + num(e.fake.minValue)});
        it.push_back({"maxValue", "\"maxValue\": " + num(e.fake.maxValue)});
        it.push_back({"isVirtual", "\"isVirtual\": true"});
        pt += (visibleCount ? ",\n" : "\n");
        pt += "    {\n" + joinMembers("     ", it, e.fake.extras, "") + "\n    }";
    }
    pt += (visibleCount == 0 && !e.fakeThreshold ? "]" : "\n   ]");
    top.push_back({"parameters", pt});

    std::string mt = "\"meters\": [";
    for (size_t i = 0; i < e.meters.size(); ++i) {
        Items it;
        it.push_back({"id", "\"id\": " + std::to_string(e.meters[i].id)});
        it.push_back({"name", "\"name\": \"" + esc(e.meters[i].name) + "\""});
        if (e.meters[i].useMapsTo && !meterMapsToValue(e).empty())
            it.push_back({"mapsTo", "\"mapsTo\": \"" + meterMapsToValue(e) + "\""});
        mt += (i ? ",\n" : "\n");
        mt += "    {\n" + joinMembers("     ", it, e.meters[i].extras, "") + "\n    }";
    }
    mt += (e.meters.empty() ? "]" : "\n   ]");
    top.push_back({"meters", mt});

    return "  {\n" + joinMembers("   ", top, e.extras, "parameters") + "\n  }";
}

static std::string serializeMaps(const std::vector<Entry>& entries) {
    std::string mapsText = "\"maps\": [\n";
    for (size_t i = 0; i < entries.size(); ++i) {
        if (i) mapsText += ",\n";
        mapsText += serializeEntry(entries[i]);
    }
    mapsText += "\n ]";
    Items top;
    top.push_back({"maps", mapsText});
    return "{\n" + joinMembers(" ", top, gTopExtras, "") + "\n}\n";
}

// ---------- JSON reading ----------

// A comma directly before } or ] (not valid JSON). Returns its byte position.
static bool jsFindTrailingComma(NSData* data, size_t& pos) {
    const char* b = (const char*)data.bytes;
    const size_t n = (size_t)data.length;
    bool inStr = false, pending = false;
    size_t pend = 0;
    for (size_t i = 0; i < n; ++i) {
        char c = b[i];
        if (inStr) { if (c == '\\') ++i; else if (c == '"') inStr = false; continue; }
        if (c == '"') { inStr = true; pending = false; continue; }
        if (isspace((unsigned char)c)) continue;
        if (c == ',') { pending = true; pend = i; continue; }
        if ((c == '}' || c == ']') && pending) { pos = pend; return true; }
        pending = false;
    }
    return false;
}

static std::string jsonLineDetail(NSData* data, size_t pos, const std::string& head) {
    const char* b = (const char*)data.bytes;
    const size_t n = (size_t)data.length;
    if (pos > n) pos = n;
    size_t line = 1, ls = 0;
    for (size_t i = 0; i < pos; ++i) if (b[i] == '\n') { ++line; ls = i + 1; }
    size_t le = ls;
    while (le < n && b[le] != '\n' && b[le] != '\r') ++le;
    return head + " Line " + std::to_string(line) + ", column " + std::to_string(pos - ls + 1) + ":\n\n" + std::string(b + ls, le - ls);
}

// A readable description of where (line/column and the text of the line) a JSON file is invalid
static std::string jsonErrorDetail(NSData* data, NSError* jerr) {
    std::string out = "The file is not valid JSON.";
    NSNumber* idx = jerr.userInfo[@"NSJSONSerializationErrorIndex"];
    NSString* dbg = jerr.userInfo[@"NSDebugDescription"];
    if ([idx isKindOfClass:[NSNumber class]]) {
        const char* b = (const char*)data.bytes;
        size_t pos = (size_t)idx.unsignedLongLongValue, n = (size_t)data.length;
        if (pos > n) pos = n;
        size_t line = 1, ls = 0;
        for (size_t i = 0; i < pos; ++i) if (b[i] == '\n') { ++line; ls = i + 1; }
        size_t le = ls;
        while (le < n && b[le] != '\n' && b[le] != '\r') ++le;
        out += " The problem is at line " + std::to_string(line) + ", column " + std::to_string(pos - ls + 1) + ":\n\n" +
               std::string(b + ls, le - ls);
        out += "\n\nTip: a comma after the last item of a list or object, or a missing comma between items, is the most common cause. "
               "Look at this line and the line just above it.";
    } else if ([dbg isKindOfClass:[NSString class]] && dbg.length) {
        out += std::string(" ") + dbg.UTF8String;
    }
    return out;
}

// Only set by the folder check: files named SCMap... may leave out paramId.
static bool gAllowMissingParamId = false;

static bool parseJSONFile(NSString* path, std::vector<Entry>& out, std::string& err) {
    NSData* data = [NSData dataWithContentsOfFile:path];
    if (!data) { err = "Could not read the file"; return false; }
    {
        size_t tcPos = 0;
        if (jsFindTrailingComma(data, tcPos)) {
            err = jsonLineDetail(data, tcPos,
                "The file is not valid JSON: there is a comma right before a closing } or ]. Remove that comma and open the file again.");
            return false;
        }
    }
    NSError* jerr = nil;
    id root = [NSJSONSerialization JSONObjectWithData:data options:0 error:&jerr];
    if (!root) {
        err = jerr ? jsonErrorDetail(data, jerr) : std::string("Not a valid JSON file.");
        return false;
    }
    if (![root isKindOfClass:[NSDictionary class]]) { err = "Unexpected file layout (no top-level object)"; return false; }
    NSArray* maps = ((NSDictionary*)root)[@"maps"];
    if (![maps isKindOfClass:[NSArray class]] || maps.count == 0) {
        err = "The file has no \"maps\" list";
        return false;
    }
    // Order-preserving scan, so lines the app has no field for can be kept in place
    std::vector<JsMember> topMem;
    std::vector<std::string> mapRaws;
    {
        std::string text((const char*)data.bytes, (size_t)data.length);
        if (jsMembers(text, topMem)) {
            for (const JsMember& m : topMem) if (m.key == "maps") jsElements(m.raw, mapRaws);
        }
    }
    std::vector<Extra> topExtras = collectExtras(topMem, {"maps"});
    std::vector<Entry> result;
    for (id m in maps) {
        if (![m isKindOfClass:[NSDictionary class]]) { err = "Map number " + std::to_string(result.size() + 1) + " is not an object (unexpected layout)"; return false; }
        NSDictionary* md = (NSDictionary*)m;
        std::string mapLabel = "Map number " + std::to_string(result.size() + 1);
        {
            NSString* lbl = md[@"mapName"];
            if ([lbl isKindOfClass:[NSString class]] && lbl.length) mapLabel += " (mapName \"" + toStd(lbl) + "\")";
        }
        NSString* pid = md[@"pluginId"];
        NSString* pn = md[@"pluginName"];
        NSArray* ps = md[@"parameters"];
        if (![pid isKindOfClass:[NSString class]] || ![pn isKindOfClass:[NSString class]]) {
            err = mapLabel + " is missing pluginId or pluginName";
            return false;
        }
        if (![ps isKindOfClass:[NSArray class]]) { err = mapLabel + " is missing the \"parameters\" list"; return false; }

        Entry e;
        e.pluginId = std::string(pid.UTF8String ? pid.UTF8String : "");
        e.pluginName = std::string(pn.UTF8String ? pn.UTF8String : "");
        NSString* dn = md[@"displayName"];
        if ([dn isKindOfClass:[NSString class]]) e.displayName = std::string(dn.UTF8String ? dn.UTF8String : "");
        NSString* mn = md[@"mapName"];
        if ([mn isKindOfClass:[NSString class]] && mn.length > 0) e.mapName = toStd(mn);
        NSString* mt = md[@"mapType"];
        if ([mt isKindOfClass:[NSString class]] && mt.length > 0) e.mapType = toStd(mt);
        if (md[@"externalThreshold"] != nil) e.fakeThreshold = true;
        std::vector<std::string> paramRaws, meterRaws;
        {
            std::vector<JsMember> mmem;
            const size_t mi = result.size();
            if (mi < mapRaws.size() && jsMembers(mapRaws[mi], mmem)) {
                for (const JsMember& mm : mmem) {
                    if (mm.key == "parameters") jsElements(mm.raw, paramRaws);
                    if (mm.key == "meters") jsElements(mm.raw, meterRaws);
                }
                e.extras = collectExtras(mmem, {"mapName", "mapType", "pluginId", "pluginName", "displayName",
                    "displayNameShort", "autoMakeup", "collectionId", "estimateDisplayCurves", "estimateGrMeter",
                    "parameters", "meters", "externalThreshold"});
            }
        }
        e.defaultDisplayName = e.displayName.empty() ? e.pluginName : e.displayName;
        NSString* dns = md[@"displayNameShort"];
        if ([dns isKindOfClass:[NSString class]] && dns.length > 0) e.displayNameShort = toStd(dns);
        else e.displayNameShort = defaultShortName(e.displayName.empty() ? e.pluginName : e.displayName);
        NSNumber* amk = md[@"autoMakeup"];
        if ([amk isKindOfClass:[NSNumber class]]) {
            std::string chosen = num(amk.doubleValue);
            for (NSInteger k = 0; k < kAutoMakeupCount; ++k)
                if (fabs(atof(kAutoMakeupValues[k]) - amk.doubleValue) < 1e-9) chosen = kAutoMakeupValues[k];
            e.autoMakeup = chosen;
        }
        NSString* cid = md[@"collectionId"];
        if ([cid isKindOfClass:[NSString class]] && cid.length > 0) {
            NSString* pre = [NSString stringWithUTF8String:kCollectionPrefix];
            NSString* rest = [cid hasPrefix:pre] ? [cid substringFromIndex:pre.length] : cid;
            e.collectionId = toStd(normalizeCollectionId(rest));
        }
        NSNumber* edc = md[@"estimateDisplayCurves"];
        if ([edc isKindOfClass:[NSNumber class]]) e.estimateDisplayCurves = edc.boolValue;
        NSNumber* egr = md[@"estimateGrMeter"];
        if ([egr isKindOfClass:[NSNumber class]]) e.estimateGrMeter = egr.boolValue;
        if (e.mapType != "SSX_TYPE_CONSOLE1_COMPRESSOR") e.estimateGrMeter = false;   // only possible with Comp
        size_t paramRawIndex = 0;
        for (id p in ps) {
            if (![p isKindOfClass:[NSDictionary class]]) { err = mapLabel + ", parameter number " + std::to_string(paramRawIndex + 1) + " is not an object (unexpected layout)"; return false; }
            NSDictionary* pd = (NSDictionary*)p;
            const size_t curParam = paramRawIndex++;
            NSNumber* virt = pd[@"isVirtual"];
            if ([virt isKindOfClass:[NSNumber class]] && virt.boolValue) {      // the FakeThreshold parameter
                e.fakeThreshold = true;
                Param fk = makeFakeParam();
                NSNumber* fv = pd[@"value"];
                if ([fv isKindOfClass:[NSNumber class]]) fk.value = fv.doubleValue;
                NSNumber* fmin = pd[@"minValue"];
                if ([fmin isKindOfClass:[NSNumber class]]) fk.minValue = fmin.doubleValue;
                NSNumber* fmax = pd[@"maxValue"];
                if ([fmax isKindOfClass:[NSNumber class]]) fk.maxValue = fmax.doubleValue;
                NSString* fmt = pd[@"mapsTo"];
                if ([fmt isKindOfClass:[NSString class]]) fk.mapsTo = toStd(fmt);
                std::vector<JsMember> fmem;
                if (curParam < paramRaws.size() && jsMembers(paramRaws[curParam], fmem))
                    fk.extras = collectExtras(fmem, {"id", "name", "mapsTo", "value", "minValue", "maxValue", "isVirtual"});
                e.fake = fk;
                continue;
            }
            NSNumber* idn = pd[@"id"];
            NSNumber* pidn = pd[@"paramId"];
            NSString* nm = pd[@"name"];
            NSNumber* v = pd[@"value"];
            Param pr;
            pr.missId = ![idn isKindOfClass:[NSNumber class]];
            pr.missParamId = ![pidn isKindOfClass:[NSNumber class]];
            pr.missName = ![nm isKindOfClass:[NSString class]];
            pr.missValue = ![v isKindOfClass:[NSNumber class]];
            pr.rawIndex = (int)curParam;
            pr.id = pr.missId ? -1 : idn.longLongValue;
            pr.paramId = pr.missParamId ? 0 : pidn.unsignedLongLongValue;
            pr.name = pr.missName ? std::string() : std::string(nm.UTF8String ? nm.UTF8String : "");
            pr.value = pr.missValue ? 0.0 : v.doubleValue;
            NSString* pmt = pd[@"mapsTo"];
            if ([pmt isKindOfClass:[NSString class]]) pr.mapsTo = toStd(pmt);
            NSString* pdn = pd[@"displayName"];
            if ([pdn isKindOfClass:[NSString class]]) pr.displayName = toStd(pdn);
            NSString* pkm = pd[@"knobMode"];
            if ([pkm isKindOfClass:[NSString class]]) pr.knobMode = toStd(pkm);
            id psv = pd[@"setValueForDisplay"];
            if ([psv isKindOfClass:[NSNumber class]]) {
                if (CFGetTypeID((__bridge CFTypeRef)psv) == CFBooleanGetTypeID()) pr.setValueForDisplay = [psv boolValue] ? "true" : "false";
                else pr.setValueForDisplay = num([psv doubleValue]);
            } else if ([psv isKindOfClass:[NSString class]]) {
                pr.setValueForDisplay = "\"" + esc(toStd(psv)) + "\"";                 // a text in the file: kept as written, but not valid
            } else if ([psv isKindOfClass:[NSNull class]]) {
                pr.setValueForDisplay = "null";
            }
            NSNumber* pmin = pd[@"minValue"];
            if ([pmin isKindOfClass:[NSNumber class]]) { pr.hasMin = true; pr.minValue = pmin.doubleValue; }
            NSNumber* pmax = pd[@"maxValue"];
            if ([pmax isKindOfClass:[NSNumber class]]) { pr.hasMax = true; pr.maxValue = pmax.doubleValue; }
            {
                std::vector<JsMember> pmem;
                const size_t pi = curParam;
                if (pi < paramRaws.size() && jsMembers(paramRaws[pi], pmem)) {
                    std::vector<std::string> known = {"id", "paramId", "name", "mapsTo", "value", "minValue",
                        "maxValue", "displayName", "knobMode", "setValueForDisplay"};
                    for (const JsMember& m : pmem) {
                        int gq = 0;
                        if (m.key == "guiQuantization" && jsValidGuiQ(m.raw, gq)) {
                            pr.guiQuantization = gq;
                            known.push_back("guiQuantization");
                        }
                    }
                    pr.extras = collectExtras(pmem, known);
                }
            }
            e.params.push_back(pr);
        }
        NSArray* ms = md[@"meters"];
        if ([ms isKindOfClass:[NSArray class]]) {
            size_t meterIndex = 0;
            for (id mt in ms) {
                const size_t curMeter = meterIndex++;
                if (![mt isKindOfClass:[NSDictionary class]]) continue;
                NSDictionary* mtd = (NSDictionary*)mt;
                NSNumber* idn = mtd[@"id"];
                NSString* nm = mtd[@"name"];
                if (![idn isKindOfClass:[NSNumber class]] || ![nm isKindOfClass:[NSString class]]) continue;
                Meter me;
                me.id = idn.longLongValue;
                me.name = std::string(nm.UTF8String ? nm.UTF8String : "");
                std::vector<JsMember> memb;
                if (curMeter < meterRaws.size() && jsMembers(meterRaws[curMeter], memb)) {
                    std::vector<std::string> known = {"id", "name"};
                    NSString* mps = mtd[@"mapsTo"];
                    bool anyChecked = false;
                    for (const Meter& om : e.meters) if (om.useMapsTo) anyChecked = true;
                    const std::string want = meterMapsToValue(e);
                    if ([mps isKindOfClass:[NSString class]] && !want.empty() && !anyChecked && toStd(mps) == want) {
                        me.useMapsTo = true;            // otherwise it stays an unknown line and is kept as it is
                        known.push_back("mapsTo");
                    }
                    me.extras = collectExtras(memb, known);
                }
                e.meters.push_back(me);
            }
        }
        result.push_back(e);
    }
    out = result;
    gTopExtras = topExtras;
    return true;
}

// ---------- Read one plugin class from a .vst3 file ----------

// Checks one .json file without opening it in the app. An empty list = no problems found.
static std::vector<std::string> checkJsonFile(NSString* path) {
    std::vector<std::string> out;
    std::vector<Entry> es;
    std::string err;
    NSString* fn = path.lastPathComponent;
    bool isSCFile = [fn hasPrefix:@"SCMap"];          // SCMap... files: paramId is not required
    gAllowMissingParamId = isSCFile;
    bool parsedOk = parseJSONFile(path, es, err);
    gAllowMissingParamId = false;
    if (!parsedOk) { out.push_back(err); return out; }

    for (size_t i = 0; i < es.size(); ++i) {
        const Entry& e = es[i];
        const std::string mw = "Map \"" + e.mapName + "\": ";
        for (size_t j = i + 1; j < es.size(); ++j) {
            if (es[j].mapName == e.mapName)
                out.push_back("Two maps have the mapName \"" + e.mapName + "\"");
            if (es[j].mapType == e.mapType && effectiveDisplayName(es[j]) == effectiveDisplayName(e))
                out.push_back("Maps \"" + e.mapName + "\" and \"" + es[j].mapName + "\" have the same mapType and the same displayName \"" + effectiveDisplayName(e) + "\"");
        }
        int ti = -1;
        for (int k = 0; k < kMapTypeCount; ++k) if (e.mapType == kMapTypes[k]) ti = k;
        if (ti < 0) out.push_back(mw + "unknown mapType \"" + e.mapType + "\"");
        const std::vector<std::string>& allowed = mapsToItems(ti);
        if (!e.autoMakeup.empty()) {
            bool okAm = false;
            for (NSInteger k = 0; k < kAutoMakeupCount; ++k) if (e.autoMakeup == kAutoMakeupValues[k]) okAm = true;
            if (!okAm) out.push_back(mw + "autoMakeup " + e.autoMakeup + " is not one of 0, 0.25, 0.5, 0.75, 1");
        }

        std::map<unsigned long long, int> seenPid;
        long long prevId = -1;
        bool firstP = true;
        for (const Param& p : e.params) {
            {
                const std::string miss = missingFieldsText(p, isSCFile);
                if (!miss.empty()) {
                    std::string m = "Map number " + std::to_string(i + 1) + ", parameter number " + std::to_string(p.rawIndex + 1);
                    if (!p.missName) m += " (name \"" + p.name + "\")";
                    else if (!p.missId) m += " (id " + std::to_string(p.id) + ")";
                    out.push_back(m + " is missing: " + miss + " (or the value has the wrong type, for example a number written as text)");
                    continue;                                                   // the other checks need these fields
                }
            }
            const std::string pw = "Map \"" + e.mapName + "\", id " + std::to_string(p.id) + " (" + p.name + "): ";
            if (!firstP && p.id <= prevId) out.push_back(pw + "the id is not higher than the id before it");
            firstP = false;
            prevId = p.id;
            if (!isSCFile && seenPid[p.paramId]++ == 1) out.push_back(pw + "paramId " + std::to_string(p.paramId) + " is used by more than one parameter");
            if (p.value < 0 || p.value > 1) out.push_back(pw + "value " + num(p.value) + " is outside 0-1");
            if ((p.hasMin && (p.minValue < 0 || p.minValue > 1)) || (p.hasMax && (p.maxValue < 0 || p.maxValue > 1)))
                out.push_back(pw + "minValue / maxValue must be within 0-1 (minValue above maxValue is allowed, it flips the direction)");
            if (!p.mapsTo.empty() && ti >= 0 && std::find(allowed.begin(), allowed.end(), p.mapsTo) == allowed.end())
                out.push_back(pw + "mapsTo \"" + p.mapsTo + "\" does not belong to this mapType");
            if (!p.knobMode.empty()) {
                bool okK = false;
                for (NSInteger k = 0; k < kKnobModeCount; ++k) if (p.knobMode == kKnobModes[k]) okK = true;
                if (!okK) out.push_back(pw + "unknown knobMode \"" + p.knobMode + "\"");
            }
            if (setValueForDisplayInvalid(p.setValueForDisplay))
                out.push_back(pw + "setValueForDisplay " + p.setValueForDisplay + " must be a number from 0.0 to 1.0 with one decimal");
            for (const Extra& x : p.extras)
                if (x.key == "guiQuantization") out.push_back(pw + "guiQuantization must be a whole number from 2 to 15");
        }
        if (e.fakeThreshold && !e.fake.mapsTo.empty() && ti >= 0 &&
            std::find(allowed.begin(), allowed.end(), e.fake.mapsTo) == allowed.end())
            out.push_back(mw + "FakeThreshold: mapsTo \"" + e.fake.mapsTo + "\" does not belong to this mapType");

        std::vector<Entry> one{e};
        std::string dup = duplicateMapsToText(one);
        size_t pos = 0;
        while (pos < dup.size()) {
            size_t nl = dup.find('\n', pos);
            if (nl == std::string::npos) nl = dup.size();
            if (nl > pos) out.push_back("The same mapsTo is used more than once - " + dup.substr(pos, nl - pos));
            pos = nl + 1;
        }
        int ticked = 0;
        for (const Meter& m : e.meters) if (m.useMapsTo) ++ticked;
        if (ticked > 1) out.push_back(mw + "more than one meter has a mapsTo line (only one is allowed)");
        if (ticked > 0 && meterMapsToValue(e).empty()) out.push_back(mw + "a meter has a mapsTo line, but meters only work for mapType Comp and Shape");
    }
    return out;
}

// ---------- Folder check: find the place of a problem in the text of a file (for the editor) ----------

// Range of object number `index` (0-based) in a JSON array whose text starts at `from` (just after the "[").
static NSRange jsonNthObject(NSString* text, NSUInteger from, NSUInteger limit, NSUInteger index) {
    NSUInteger depth = 0, count = 0, start = 0;
    BOOL inStr = NO;
    for (NSUInteger i = from; i < limit && i < text.length; ++i) {
        unichar c = [text characterAtIndex:i];
        if (inStr) { if (c == '\\') ++i; else if (c == '"') inStr = NO; continue; }
        if (c == '"') { inStr = YES; continue; }
        if (c == '{' || c == '[') { if (depth == 0 && c == '{') start = i; ++depth; }
        else if (c == '}' || c == ']') {
            if (depth == 0) break;
            --depth;
            if (depth == 0 && c == '}') { if (count == index) return NSMakeRange(start, i - start + 1); ++count; }
        }
    }
    return NSMakeRange(NSNotFound, 0);
}

// Removes every comma that stands right before a closing } or ] (only outside strings; nothing else is changed).
static NSString* removeTrailingCommas(NSString* text, NSUInteger* count) {
    const NSUInteger n = text.length;
    NSMutableString* out = [NSMutableString stringWithCapacity:n];
    NSUInteger removed = 0, runStart = 0;
    BOOL inStr = NO;
    for (NSUInteger i = 0; i < n; ++i) {
        unichar c = [text characterAtIndex:i];
        if (inStr) { if (c == '\\') ++i; else if (c == '"') inStr = NO; continue; }
        if (c == '"') { inStr = YES; continue; }
        if (c != ',') continue;
        NSUInteger j = i + 1;
        while (j < n) {
            unichar d = [text characterAtIndex:j];
            if (d == ' ' || d == '\t' || d == '\n' || d == '\r') ++j; else break;
        }
        if (j < n && ([text characterAtIndex:j] == '}' || [text characterAtIndex:j] == ']')) {
            [out appendString:[text substringWithRange:NSMakeRange(runStart, i - runStart)]];
            runStart = i + 1;
            ++removed;
        }
    }
    if (count) *count = removed;
    if (!removed) return text;
    [out appendString:[text substringFromIndex:runStart]];
    return out;
}

static NSRange rxFind(NSString* text, NSString* pattern, NSRange within) {
    NSRegularExpression* re = [NSRegularExpression regularExpressionWithPattern:pattern options:0 error:nil];
    if (!re) return NSMakeRange(NSNotFound, 0);
    return [re rangeOfFirstMatchInString:text options:0 range:within];
}

static NSString* rxGroup(NSString* s, NSString* pattern, NSUInteger group) {
    NSRegularExpression* re = [NSRegularExpression regularExpressionWithPattern:pattern options:0 error:nil];
    if (!re) return nil;
    NSTextCheckingResult* m = [re firstMatchInString:s options:0 range:NSMakeRange(0, s.length)];
    if (!m || group >= m.numberOfRanges) return nil;
    NSRange r = [m rangeAtIndex:group];
    if (r.location == NSNotFound) return nil;
    return [s substringWithRange:r];
}

// The text of a problem (from checkJsonFile) -> the part of the file text to highlight. location == NSNotFound: unknown.
static NSRange problemRangeInText(NSString* text, NSString* msg) {
    const NSRange none = NSMakeRange(NSNotFound, 0);
    const NSUInteger n = text.length;

    // 1) JSON syntax errors give a line and a column
    NSString* sLine = rxGroup(msg, @"[Ll]ine ([0-9]+), column ([0-9]+)", 1);
    NSString* sCol  = rxGroup(msg, @"[Ll]ine ([0-9]+), column ([0-9]+)", 2);
    if (sLine && sCol) {
        NSUInteger line = (NSUInteger)sLine.integerValue, col = (NSUInteger)sCol.integerValue;
        NSUInteger ls = 0, ln = 1;
        while (ls < n && ln < line) { if ([text characterAtIndex:ls] == '\n') ++ln; ++ls; }
        NSUInteger le = ls;
        while (le < n) { unichar c = [text characterAtIndex:le]; if (c == '\n' || c == '\r') break; ++le; }
        NSUInteger at = ls + (col > 0 ? col - 1 : 0);
        if (at > le) at = le;
        if (at < n && [text characterAtIndex:at] == ',') return NSMakeRange(at, 1);
        if ([msg containsString:@"comma right before"]) {
            NSInteger k = (NSInteger)at - 1;
            while (k >= 0) {
                unichar c = [text characterAtIndex:(NSUInteger)k];
                if (c == ' ' || c == '\t' || c == '\n' || c == '\r') --k; else break;
            }
            if (k >= 0 && [text characterAtIndex:(NSUInteger)k] == ',') return NSMakeRange((NSUInteger)k, 1);
        }
        return NSMakeRange(ls, le > ls ? le - ls : (ls < n ? 1 : 0));
    }

    // 1b) "Map number N ... parameter number M ...": found by counting the objects in the file
    NSString* sMapNo = rxGroup(msg, @"^Map number ([0-9]+)", 1);
    if (sMapNo) {
        NSUInteger mapNo = (NSUInteger)sMapNo.integerValue;
        NSString* sParNo = rxGroup(msg, @"^Map number [0-9]+.*?, parameter number ([0-9]+)", 1);
        NSRange mk = rxFind(text, @"\"maps\"\\s*:\\s*\\[", NSMakeRange(0, n));
        if (mk.location == NSNotFound || mapNo == 0) return none;
        NSRange mo = jsonNthObject(text, NSMaxRange(mk), n, mapNo - 1);
        if (mo.location == NSNotFound) return none;
        if (sParNo) {
            NSRange pk = rxFind(text, @"\"parameters\"\\s*:\\s*\\[", mo);
            if (pk.location != NSNotFound) {
                NSRange po = jsonNthObject(text, NSMaxRange(pk), NSMaxRange(mo), (NSUInteger)sParNo.integerValue - 1);
                if (po.location != NSNotFound) return po;
            }
        }
        NSUInteger e1 = mo.location, nl = 0;
        while (e1 < NSMaxRange(mo)) { if ([text characterAtIndex:e1] == '\n' && ++nl == 2) break; ++e1; }
        return NSMakeRange(mo.location, e1 - mo.location);
    }

    // 2) problems with a map or a parameter: find the map by its mapName, then the parameter by its id
    NSString* mapName = nil;
    long long pid = -1;
    BOOL second = NO;
    NSString* g1 = rxGroup(msg, @"^Map \"(.*?)\", id (-?[0-9]+) \\(", 1);
    if (g1) {
        mapName = g1;
        pid = rxGroup(msg, @"^Map \"(.*?)\", id (-?[0-9]+) \\(", 2).longLongValue;
    } else if ((g1 = rxGroup(msg, @"^Map \"(.*?)\": ", 1))) {
        mapName = g1;
    } else if ((g1 = rxGroup(msg, @"^Two maps have the mapName \"(.*)\"$", 1))) {
        mapName = g1;
        second = YES;
    } else if ((g1 = rxGroup(msg, @"^Maps \"(.*?)\" and \"(.*?)\" have the same", 2))) {
        mapName = g1;
    }
    if (!mapName) return none;

    NSString* mapPat = [NSString stringWithFormat:@"\"mapName\"\\s*:\\s*\"%@\"", [NSRegularExpression escapedPatternForString:mapName]];
    NSRegularExpression* re = [NSRegularExpression regularExpressionWithPattern:mapPat options:0 error:nil];
    NSArray<NSTextCheckingResult*>* ms = re ? [re matchesInString:text options:0 range:NSMakeRange(0, n)] : @[];
    if (ms.count == 0) return none;
    NSRange mapHit = ms[(second && ms.count > 1) ? 1 : 0].range;
    NSUInteger after = NSMaxRange(mapHit);
    NSRange nx = rxFind(text, @"\"mapName\"\\s*:", NSMakeRange(after, n - after));
    NSUInteger regionEnd = (nx.location == NSNotFound) ? n : nx.location;
    NSRange region = NSMakeRange(mapHit.location, regionEnd - mapHit.location);

    NSString* valPat = @"\\s*:\\s*(\"(?:[^\"\\\\]|\\\\.)*\"|[^,\\n\\}\\]]+)";
    auto keyHit = [&](NSString* key, NSRange within) -> NSRange {
        return rxFind(text, [NSString stringWithFormat:@"\"%@\"%@", key, valPat], within);
    };

    if (pid < 0) {
        NSString* key = nil;
        if ([msg containsString:@"unknown mapType"]) key = @"mapType";
        else if ([msg containsString:@"autoMakeup"]) key = @"autoMakeup";
        if (key) { NSRange h = keyHit(key, region); if (h.location != NSNotFound) return h; }
        if ([msg containsString:@"FakeThreshold"]) {
            NSRange h = rxFind(text, @"\"name\"\\s*:\\s*\"FakeThreshold\"", region);
            if (h.location != NSNotFound) {
                NSRange m2 = keyHit(@"mapsTo", NSMakeRange(h.location, NSMaxRange(region) - h.location));
                return m2.location != NSNotFound ? m2 : h;
            }
        }
        return mapHit;
    }

    NSString* idPat = [NSString stringWithFormat:@"\"id\"\\s*:\\s*%lld\\b", pid];
    NSRange idHit = rxFind(text, idPat, region);
    if (idHit.location == NSNotFound) return mapHit;
    NSUInteger ps = NSMaxRange(idHit);
    NSRange nid = rxFind(text, @"\"id\"\\s*:", NSMakeRange(ps, NSMaxRange(region) - ps));
    NSRange preg = NSMakeRange(idHit.location, (nid.location == NSNotFound ? NSMaxRange(region) : nid.location) - idHit.location);

    NSRange sep = [msg rangeOfString:@"): "];
    NSString* rest = sep.location != NSNotFound ? [msg substringFromIndex:NSMaxRange(sep)] : msg;
    NSArray<NSArray<NSString*>*>* order = @[
        @[@"the id is not higher", @"id"], @[@"paramId", @"paramId"], @[@"is outside 0-1", @"value"],
        @[@"minValue", @"minValue"], @[@"mapsTo", @"mapsTo"], @[@"displayName", @"displayName"],
        @[@"knobMode", @"knobMode"], @[@"setValueForDisplay", @"setValueForDisplay"], @[@"guiQuantization", @"guiQuantization"] ];
    for (NSArray<NSString*>* kw in order) {
        if (![rest containsString:kw[0]]) continue;
        NSString* key = kw[1];
        NSRange h = [key isEqualToString:@"id"] ? idHit : keyHit(key, preg);
        if (h.location == NSNotFound && [key isEqualToString:@"minValue"]) h = keyHit(@"maxValue", preg);
        if (h.location != NSNotFound) return h;
        break;
    }
    return idHit;
}

// collectionId that is filled in automatically for some vendors (the vendor name is compared in lower case, without spaces and signs).
// All other vendors: empty, as before. The field can still be edited.
static std::string collectionForVendor(const std::string& vendor) {
    std::string v;
    for (unsigned char c : vendor) if (isalnum(c)) v += (char)tolower(c);
    struct VC { const char* key; const char* id; };
    static const VC table[] = {
        {"oeksound", "OEKSOUND"}, {"universalaudio", "UADX"}, {"softube", "SOFTUBE"}, {"pluginalliance", "PA"},
        {"slatedigital", "SLATEDIGITAL"}, {"soundtheory", "SOUNDTHEORY"}, {"soundtoys", "SOUNDTOYS"},
        {"toneprojects", "TONEPROJECTS"}, {"valhalla", "VALHALLA"}, {"sonnox", "SONNOX"},
        {"schwabedigital", "SCHWABEDIGITAL"}, {"relabdevelopment", "RELABDEVELOPMENT"}, {"liquidsonics", "LIQUIDSONICS"},
        {"fabfilter", "FABFILTER"}, {"izotope", "IZOTOPE"}, {"kazrog", "KAZROG"}, {"arturia", "ARTURIA"},
        {"solidstatelogic", "SSL"}
    };
    for (const VC& t : table) if (v.find(t.key) != std::string::npos) return t.id;
    if (v.compare(0, 3, "ssl") == 0) return "SSL";           // "SSL" only at the start of the name (so it is not found inside other names)
    return "";
}

static bool buildEntry(const VST3::Hosting::PluginFactory& factory,
                       const VST3::Hosting::ClassInfo& ci,
                       Entry& entry, std::string& err) {
    using namespace Steinberg;
    using namespace Steinberg::Vst;

    IPtr<IComponent> component = factory.createInstance<IComponent>(ci.ID());
    IPtr<IEditController> controller;
    bool separateController = false;

    if (!component) { err = "Could not create plugin instance"; return false; }
    if (component->initialize(&gHost) != kResultOk) { err = "Plugin could not be initialized"; return false; }

    IEditController* raw = nullptr;
    if (component->queryInterface(IEditController::iid, (void**)&raw) == kResultOk && raw) {
        controller = owned(raw);
    } else {
        TUID cid;
        if (component->getControllerClassId(cid) == kResultTrue) {
            IEditController* c2 = nullptr;
            if (factory.get()->createInstance(cid, IEditController::iid, (void**)&c2) == kResultOk && c2) {
                controller = owned(c2);
                controller->initialize(&gHost);
                separateController = true;
            }
        }
    }
    if (!controller) {
        component->terminate();
        err = "Plugin has no edit controller";
        return false;
    }

    FUnknownPtr<IConnectionPoint> compCP(component);
    FUnknownPtr<IConnectionPoint> ctrlCP(controller);
    if (separateController && compCP && ctrlCP) {
        compCP->connect(ctrlCP);
        ctrlCP->connect(compCP);
    }

    struct P { int32 index; ParamID pid; std::string name; double value; bool readOnly; std::string type; };
    std::vector<P> params;
    int32 count = controller->getParameterCount();
    for (int32 i = 0; i < count; ++i) {
        ParameterInfo pi{};
        if (controller->getParameterInfo(i, pi) != kResultOk) continue;
        P p;
        p.index = i;
        p.pid = pi.id;
        p.name = utf8(pi.title);
        p.value = controller->getParamNormalized(pi.id);
        p.readOnly = (pi.flags & ParameterInfo::kIsReadOnly) != 0;
        p.type = paramTypeText(pi.stepCount, pi.flags);
        params.push_back(p);
    }

    // Gain reduction via PreSonus IGainReductionInfo (implemented by the edit controller)
    bool hasGainReduction = false;
    {
        FUID grIID(0x8e3c292c, 0x95924f9d, 0xb2590b1e, 0x100e4198);
        Presonus::IGainReductionInfo* gr = nullptr;
        if (controller->queryInterface(grIID.toTUID(), (void**)&gr) == kResultOk && gr) {
            hasGainReduction = true;
            gr->release();
        } else {
            gr = nullptr;
            if (component->queryInterface(grIID.toTUID(), (void**)&gr) == kResultOk && gr) {
                hasGainReduction = true;
                gr->release();
            }
        }
    }

    entry = Entry();
    entry.pluginId = dashedID(ci.ID().toString());
    entry.displayName = ci.name();
    entry.defaultDisplayName = entry.displayName;
    entry.displayNameShort = defaultShortName(entry.displayName);
    entry.vendor = ci.vendor();
    if (entry.vendor.empty()) entry.vendor = factory.info().vendor();
    entry.collectionId = collectionForVendor(entry.vendor);

    gParamType.clear();
    for (auto& p : params) gParamType[(unsigned long long)p.pid] = p.type;
    long long running = 0;
    for (auto& p : params) {
        if (kExcludeMetersFromParameters && p.readOnly) continue;
        Param pr;
        pr.id = running++;
        pr.paramId = (unsigned long long)p.pid;
        pr.name = p.name;
        pr.value = p.value;
        entry.params.push_back(pr);
    }

    std::vector<std::string> meterNames;
    if (kIncludeReadOnlyMeters)
        for (auto& p : params) if (p.readOnly) meterNames.push_back(p.name);
    if (hasGainReduction) meterNames.push_back(kGainReductionMeterName);
    for (size_t i = 0; i < meterNames.size(); ++i) {
        Meter m;
        m.id = (long long)i;
        m.name = meterNames[i];
        entry.meters.push_back(m);
    }

    if (separateController && compCP && ctrlCP) {
        compCP->disconnect(ctrlCP);
        ctrlCP->disconnect(compCP);
    }
    if (separateController) controller->terminate();
    component->terminate();
    return true;
}

// ---------- List the audio plugins inside a .vst3 file ----------

static bool listClasses(NSString* modulePath, std::vector<std::string>& names, std::string& err) {
    std::string modErr;
    auto module = VST3::Hosting::Module::create(std::string(modulePath.UTF8String), modErr);
    if (!module) { err = "Could not load plugin: " + modErr; return false; }
    for (auto& ci : module->getFactory().classInfos())
        if (ci.category() == "Audio Module Class") names.push_back(ci.name());
    if (names.empty()) { err = "No audio plugin found in this file"; return false; }
    return true;
}

// A plugin that lies in a subfolder of a "VST3" folder gets the folder name(s) in front of its name: "Plugin Alliance/Plugin Name".
// Plugins directly in the VST3 folder (or outside any VST3 folder) keep the plain file name.
static const char* const kSubfolderSeparator = "/";
static NSString* pluginNameWithSubfolder(NSString* modulePath) {
    NSArray<NSString*>* parts = [modulePath pathComponents];
    NSInteger vst3Idx = -1;
    for (NSInteger i = (NSInteger)parts.count - 2; i >= 0; --i)           // the last "VST3" folder above the plugin
        if ([parts[(NSUInteger)i] caseInsensitiveCompare:@"VST3"] == NSOrderedSame) { vst3Idx = i; break; }
    NSString* stem = [[modulePath lastPathComponent] stringByDeletingPathExtension];
    if (vst3Idx < 0) return stem;
    NSMutableString* out = [NSMutableString string];
    for (NSInteger i = vst3Idx + 1; i < (NSInteger)parts.count - 1; ++i) {
        [out appendString:parts[(NSUInteger)i]];
        [out appendString:[NSString stringWithUTF8String:kSubfolderSeparator]];
    }
    [out appendString:stem];
    return out;
}

static bool loadPlugin(NSString* modulePath, int classIndex, Entry& entry, std::string& err) {
    std::string modErr;
    auto module = VST3::Hosting::Module::create(std::string(modulePath.UTF8String), modErr);
    if (!module) { err = "Could not load plugin: " + modErr; return false; }
    auto& factory = module->getFactory();

    int audioIndex = -1;
    for (auto& ci : factory.classInfos()) {
        if (ci.category() != "Audio Module Class") continue;
        ++audioIndex;
        if (audioIndex != classIndex) continue;
        std::string e2;
        if (!buildEntry(factory, ci, entry, e2)) { err = ci.name() + ": " + e2; return false; }
        NSString* stem = pluginNameWithSubfolder(modulePath);
        entry.pluginName = std::string(stem.UTF8String ? stem.UTF8String : "");
        return true;
    }
    err = "No audio plugin found in this file";
    return false;
}

static void runOnMain(std::function<void()> fn) {
    if ([NSThread isMainThread]) fn();
    else dispatch_async(dispatch_get_main_queue(), ^{ fn(); });
}

// ---------- Plugin GUI: a live second instance of the plugin that shows its own window ----------

// Receives the parameter changes made in the plugin's window (IComponentHandler) and resize requests (IPlugFrame)
class SCGuiHandler : public Steinberg::Vst::IComponentHandler, public Steinberg::IPlugFrame {
public:
    std::function<void(Steinberg::Vst::ParamID, double)> onPerform;
    std::function<void()> onEnd;
    std::function<void(Steinberg::int32)> onRestart;
    std::function<void(int, int)> onResize;
    std::shared_ptr<std::atomic<bool>> alive = std::make_shared<std::atomic<bool>>(true);

    Steinberg::tresult PLUGIN_API queryInterface(const Steinberg::TUID iid, void** obj) override {
        using namespace Steinberg;
        if (FUnknownPrivate::iidEqual(iid, FUnknown::iid.toTUID()) ||
            FUnknownPrivate::iidEqual(iid, Vst::IComponentHandler::iid.toTUID())) {
            *obj = static_cast<Vst::IComponentHandler*>(this); addRef(); return kResultOk;
        }
        if (FUnknownPrivate::iidEqual(iid, IPlugFrame::iid.toTUID())) {
            *obj = static_cast<IPlugFrame*>(this); addRef(); return kResultOk;
        }
        *obj = nullptr;
        return kNoInterface;
    }
    Steinberg::uint32 PLUGIN_API addRef() override { return ++refs_; }
    Steinberg::uint32 PLUGIN_API release() override {
        Steinberg::uint32 r = --refs_;
        if (r == 0) delete this;
        return r;
    }

    Steinberg::tresult PLUGIN_API beginEdit(Steinberg::Vst::ParamID) override { return Steinberg::kResultOk; }
    Steinberg::tresult PLUGIN_API performEdit(Steinberg::Vst::ParamID id, Steinberg::Vst::ParamValue v) override {
        auto cb = onPerform; auto al = alive;
        if (cb) runOnMain([cb, al, id, v]() { if (al->load()) cb(id, v); });
        return Steinberg::kResultOk;
    }
    Steinberg::tresult PLUGIN_API endEdit(Steinberg::Vst::ParamID) override {
        auto cb = onEnd; auto al = alive;
        if (cb) runOnMain([cb, al]() { if (al->load()) cb(); });
        return Steinberg::kResultOk;
    }
    Steinberg::tresult PLUGIN_API restartComponent(Steinberg::int32 flags) override {
        auto cb = onRestart; auto al = alive;
        if (cb) runOnMain([cb, al, flags]() { if (al->load()) cb(flags); });
        return Steinberg::kResultOk;
    }
    Steinberg::tresult PLUGIN_API resizeView(Steinberg::IPlugView*, Steinberg::ViewRect* r) override {
        if (!r) return Steinberg::kInvalidArgument;
        const int w = (int)(r->right - r->left), h = (int)(r->bottom - r->top);
        auto cb = onResize; auto al = alive;
        if (cb) runOnMain([cb, al, w, h]() { if (al->load()) cb(w, h); });
        return Steinberg::kResultOk;
    }

private:
    std::atomic<Steinberg::uint32> refs_{1};
};

struct GuiSession {
    VST3::Hosting::Module::Ptr module;
    Steinberg::IPtr<Steinberg::Vst::IComponent> component;
    Steinberg::IPtr<Steinberg::Vst::IEditController> controller;
    Steinberg::IPtr<Steinberg::IPlugView> view;
    SCGuiHandler* handler = nullptr;      // owned by the session once guiOpenSession has succeeded
    bool compInit = false, ctrlInit = false, separate = false, connected = false, attached = false;
    bool active = false, processing = false;
    std::thread audioThread;               // feeds the plugin with silence, like a host does, so that it considers itself "running"
    std::atomic<bool> audioRun{false};
};

// Many plugins (UA, for instance) only show a working GUI when they are activated and processing - like in a DAW
static void guiStartAudio(GuiSession* s) {
    using namespace Steinberg;
    using namespace Steinberg::Vst;
    FUnknownPtr<IAudioProcessor> proc(s->component);
    if (!proc) return;
    const int N = 512;
    const double sr = 48000.0;
    ProcessSetup setup{};
    setup.processMode = kRealtime;
    setup.symbolicSampleSize = kSample32;
    setup.maxSamplesPerBlock = N;
    setup.sampleRate = sr;
    proc->setupProcessing(setup);

    std::vector<int> inCh, outCh;
    for (int dir = 0; dir < 2; ++dir) {
        const BusDirection bd = dir == 0 ? kInput : kOutput;
        const int32 n = s->component->getBusCount(kAudio, bd);
        for (int32 i = 0; i < n; ++i) {
            BusInfo bi{};
            int ch = 0;
            if (s->component->getBusInfo(kAudio, bd, i, bi) == kResultOk) {
                ch = (int)bi.channelCount;
                if (bi.flags & BusInfo::kDefaultActive) s->component->activateBus(kAudio, bd, i, true);
            }
            if (ch < 0) ch = 0;
            if (ch > 32) ch = 32;
            (dir == 0 ? inCh : outCh).push_back(ch);
        }
    }
    if (s->component->setActive(true) != kResultOk) return;
    s->active = true;
    if (proc->setProcessing(true) == kResultOk) s->processing = true;

    s->audioRun.store(true);
    std::atomic<bool>* run = &s->audioRun;
    s->audioThread = std::thread([proc, inCh, outCh, run, N, sr]() {
        using namespace Steinberg;
        using namespace Steinberg::Vst;
        pthread_set_qos_class_self_np(QOS_CLASS_UTILITY, 0);       // the silent "audio" must never take time from the GUI
        size_t total = 0;
        for (int c : inCh) total += (size_t)c;
        for (int c : outCh) total += (size_t)c;
        std::vector<std::vector<float>> bufs(total, std::vector<float>((size_t)N, 0.f));
        std::vector<std::vector<float*>> busPtrs(inCh.size() + outCh.size());
        std::vector<AudioBusBuffers> ins(inCh.size()), outs(outCh.size());
        size_t k = 0;
        for (size_t b = 0; b < inCh.size(); ++b) {
            for (int c = 0; c < inCh[b]; ++c) busPtrs[b].push_back(bufs[k++].data());
            ins[b].numChannels = inCh[b];
            ins[b].channelBuffers32 = busPtrs[b].empty() ? nullptr : busPtrs[b].data();
        }
        for (size_t b = 0; b < outCh.size(); ++b) {
            auto& v = busPtrs[inCh.size() + b];
            for (int c = 0; c < outCh[b]; ++c) v.push_back(bufs[k++].data());
            outs[b].numChannels = outCh[b];
            outs[b].channelBuffers32 = v.empty() ? nullptr : v.data();
        }
        ProcessContext ctx{};
        ctx.sampleRate = sr;
        ctx.tempo = 120.0;
        ctx.timeSigNumerator = 4;
        ctx.timeSigDenominator = 4;
        ctx.state = ProcessContext::kTempoValid;
        int64 pos = 0;
        while (run->load()) {
            ctx.projectTimeSamples = pos;
            pos += N;
            for (auto& ins1 : ins) ins1.silenceFlags = ~(uint64)0;
            for (auto& o : outs) o.silenceFlags = 0;
            ProcessData pd;
            pd.processMode = kRealtime;
            pd.symbolicSampleSize = kSample32;
            pd.numSamples = N;
            pd.numInputs = (int32)ins.size();
            pd.numOutputs = (int32)outs.size();
            pd.inputs = ins.empty() ? nullptr : ins.data();
            pd.outputs = outs.empty() ? nullptr : outs.data();
            pd.processContext = &ctx;
            proc->process(pd);
            std::this_thread::sleep_for(std::chrono::microseconds((long long)(N / sr * 1e6)));
        }
    });
}

static void guiStopAudio(GuiSession* s) {
    using namespace Steinberg;
    using namespace Steinberg::Vst;
    s->audioRun.store(false);
    if (s->audioThread.joinable()) s->audioThread.join();
    if (s->component) {
        FUnknownPtr<IAudioProcessor> proc(s->component);
        if (proc && s->processing) proc->setProcessing(false);
        if (s->active) s->component->setActive(false);
    }
    s->processing = false;
    s->active = false;
}

static void guiCloseSession(GuiSession* s) {
    using namespace Steinberg;
    using namespace Steinberg::Vst;
    if (!s) return;
    if (s->handler) s->handler->alive->store(false);
    if (s->view) {
        s->view->setFrame(nullptr);
        if (s->attached) s->view->removed();
        s->view = nullptr;
    }
    guiStopAudio(s);
    if (s->controller) s->controller->setComponentHandler(nullptr);
    if (s->connected && s->component && s->controller) {
        FUnknownPtr<IConnectionPoint> a(s->component);
        FUnknownPtr<IConnectionPoint> b(s->controller);
        if (a && b) { a->disconnect(b); b->disconnect(a); }
    }
    if (s->controller && s->separate && s->ctrlInit) s->controller->terminate();
    s->controller = nullptr;
    if (s->component && s->compInit) s->component->terminate();
    s->component = nullptr;
    if (s->handler) { s->handler->release(); s->handler = nullptr; }
    s->module = nullptr;
    delete s;
}

// Creates a fresh instance of the plugin class and its GUI view (not yet shown). On failure nothing is left behind and
// the caller still owns 'handler'.
// Which audio class inside this .vst3 has this pluginId? (-1 = none, or the file could not be loaded)
static int findAudioClassIndex(NSString* modulePath, const std::string& pluginId) {
    std::string modErr;
    auto module = VST3::Hosting::Module::create(std::string(modulePath.UTF8String), modErr);
    if (!module) return -1;
    int idx = -1;
    for (auto& ci : module->getFactory().classInfos()) {
        if (ci.category() != "Audio Module Class") continue;
        ++idx;
        if (dashedID(ci.ID().toString()) == dashedID(pluginId)) return idx;
    }
    return -1;
}

// Looks for the plugin of an opened .json in the VST3 folders: first the exact path (with sub folder), then any .vst3 with the same
// file name below the folders. A file is only accepted when it really contains the pluginId.
static NSString* findPluginByName(const std::string& pluginName, const std::string& pluginId, int& classIdx) {
    NSString* full = [NSString stringWithUTF8String:pluginName.c_str()];
    if (full.length == 0) return nil;
    NSString* leaf = [full lastPathComponent];
    NSArray* roots = @[@"/Library/Audio/Plug-Ins/VST3", [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Audio/Plug-Ins/VST3"]];
    NSFileManager* fm = [NSFileManager defaultManager];
    NSMutableArray* cands = [NSMutableArray array];
    for (NSString* r in roots) {
        NSString* pth = [[r stringByAppendingPathComponent:full] stringByAppendingPathExtension:@"vst3"];
        if ([fm fileExistsAtPath:pth]) [cands addObject:pth];
    }
    for (NSString* r in roots) {
        NSDirectoryEnumerator* en = [fm enumeratorAtPath:r];
        for (NSString* rel in en) {
            if ([rel.pathExtension caseInsensitiveCompare:@"vst3"] != NSOrderedSame) continue;
            [en skipDescendants];
            if ([[rel.lastPathComponent stringByDeletingPathExtension] caseInsensitiveCompare:leaf] == NSOrderedSame) {
                NSString* pth = [r stringByAppendingPathComponent:rel];
                if (![cands containsObject:pth]) [cands addObject:pth];
            }
        }
    }
    for (NSString* pth in cands) {
        int i = findAudioClassIndex(pth, pluginId);
        if (i >= 0) { classIdx = i; return pth; }
    }
    return nil;
}

static GuiSession* guiOpenSession(const std::string& modulePath, int classIndex, SCGuiHandler* handler, std::string& err) {
    using namespace Steinberg;
    using namespace Steinberg::Vst;
    std::string modErr;
    auto module = VST3::Hosting::Module::create(modulePath, modErr);
    if (!module) { err = "Could not load plugin: " + modErr; return nullptr; }
    auto& factory = module->getFactory();

    GuiSession* s = new GuiSession();
    s->module = module;
    int audioIndex = -1;
    for (auto& ci : factory.classInfos()) {
        if (ci.category() != "Audio Module Class") continue;
        if (++audioIndex != classIndex) continue;
        s->component = factory.createInstance<IComponent>(ci.ID());
        break;
    }
    if (!s->component) { err = "Could not create the plugin"; guiCloseSession(s); return nullptr; }
    if (s->component->initialize(&gHost) != kResultOk) { err = "Plugin could not be initialized"; guiCloseSession(s); return nullptr; }
    s->compInit = true;

    IEditController* raw = nullptr;
    if (s->component->queryInterface(IEditController::iid, (void**)&raw) == kResultOk && raw) {
        s->controller = owned(raw);
    } else {
        TUID cid;
        if (s->component->getControllerClassId(cid) == kResultTrue) {
            IEditController* c2 = nullptr;
            if (factory.get()->createInstance(cid, IEditController::iid, (void**)&c2) == kResultOk && c2) {
                s->controller = owned(c2);
                s->separate = true;
                if (s->controller->initialize(&gHost) == kResultOk) s->ctrlInit = true;
            }
        }
    }
    if (!s->controller) { err = "Plugin has no edit controller"; guiCloseSession(s); return nullptr; }

    if (s->separate) {
        FUnknownPtr<IConnectionPoint> a(s->component);
        FUnknownPtr<IConnectionPoint> b(s->controller);
        if (a && b) { a->connect(b); b->connect(a); s->connected = true; }
    }
    s->controller->setComponentHandler(handler);
    guiStartAudio(s);

    IPlugView* v = s->controller->createView(ViewType::kEditor);
    if (!v) { err = "This plugin has no GUI window"; guiCloseSession(s); return nullptr; }
    s->view = owned(v);
    if (s->view->isPlatformTypeSupported(kPlatformTypeNSView) != kResultTrue) {
        err = "The plugin's window cannot be shown in this app (no macOS view)";
        guiCloseSession(s);
        return nullptr;
    }
    s->handler = handler;
    return s;
}

// ---------- Complete missing fields from the plugin ----------

struct CompleteFix {
    size_t ei = 0, pi = 0;                 // map and parameter
    const Param* cand = nullptr;           // the plugin's parameter
    bool fillId = false, fillPid = false, fillName = false, fillValue = false;
    std::string how;
};

// Which parameter of the plugin is this (partly missing) parameter? nullptr + `why` when it cannot be decided.
static const Param* matchPluginParam(const Param& p,
                                     const std::map<unsigned long long, const Param*>& byPid,
                                     const std::map<long long, const Param*>& byId,
                                     const std::map<std::string, std::vector<const Param*>>& byName,
                                     std::string& how, std::string& why) {
    if (!p.missParamId) {
        auto it = byPid.find(p.paramId);
        if (it == byPid.end()) { why = "paramId " + std::to_string(p.paramId) + " does not exist in the plugin"; return nullptr; }
        const Param* c = it->second;
        if (!p.missId && c->id != p.id) {
            why = "id " + std::to_string(p.id) + " and paramId " + std::to_string(p.paramId) + " point to different parameters (the plugin has this paramId at id " + std::to_string(c->id) + ")";
            return nullptr;
        }
        how = "paramId";
        return c;
    }
    if (!p.missId) {
        auto it = byId.find(p.id);
        if (it == byId.end()) { why = "id " + std::to_string(p.id) + " does not exist in the plugin"; return nullptr; }
        const Param* c = it->second;
        if (!p.missName && c->name != p.name) {
            why = "the name \"" + p.name + "\" differs from the plugin's parameter at that id (\"" + c->name + "\")";
            return nullptr;
        }
        how = p.missName ? "id (place in the plugin's list)" : "id and name";
        return c;
    }
    if (!p.missName) {
        auto it = byName.find(p.name);
        if (it == byName.end()) { why = "the plugin has no parameter called \"" + p.name + "\""; return nullptr; }
        if (it->second.size() != 1) { why = "the name \"" + p.name + "\" is used by " + std::to_string(it->second.size()) + " parameters in the plugin"; return nullptr; }
        how = "name";
        return it->second[0];
    }
    why = "id, paramId and name are all missing, so nothing tells which parameter it is";
    return nullptr;
}

// ---------- GUI ----------

// The parameter table: click and drag up/down in the "value" column changes the value; a plain click edits it as before
@protocol SCParamTableDragTarget <NSObject>
- (BOOL)dragCanStartRow:(NSInteger)row column:(NSInteger)col;
- (BOOL)cellIsInvalidAtRow:(NSInteger)row column:(NSInteger)col;
- (void)dragBeginRow:(NSInteger)row;
- (void)dragMoveBy:(double)delta;
- (void)dragEnd;
- (void)beginEditingViewRow:(NSInteger)row column:(NSInteger)col;
@end

// The selected rows are tinted orange (the accent colour of the app) instead of the system blue
static void scDrawOrangeSelection(NSTableView* tv, NSRect clip) {
    [[NSColor colorWithSRGBRed:0.949 green:0.651 blue:0.353 alpha:0.30] setFill];
    [tv.selectedRowIndexes enumerateIndexesUsingBlock:^(NSUInteger r, BOOL* stop) {
        NSRectFillUsingOperation(NSIntersectionRect([tv rectOfRow:(NSInteger)r], clip), NSCompositingOperationSourceOver);
    }];
}

@interface SCParamTable : NSTableView
@property (weak) id<SCParamTableDragTarget> dragTarget;
@end

@implementation SCParamTable
- (void)highlightSelectionInClipRect:(NSRect)clip { scDrawOrangeSelection(self, clip); }
// A cell with a value that is not valid gets a yellow background
- (void)drawRow:(NSInteger)row clipRect:(NSRect)clip {
    id<SCParamTableDragTarget> t = _dragTarget;
    if ([self isRowSelected:row]) {                              // orange selection drawn here (the system highlight is switched off)
        [[NSColor colorWithSRGBRed:0.949 green:0.651 blue:0.353 alpha:0.30] setFill];
        NSRectFillUsingOperation(NSIntersectionRect([self rectOfRow:row], clip), NSCompositingOperationSourceOver);
    }
    for (NSString* cid in @[@"setValueForDisplay", @"id", @"name", @"value"]) {
        const NSInteger ci = [self columnWithIdentifier:cid];
        if (ci >= 0 && t && [t cellIsInvalidAtRow:row column:ci]) {
            [[[NSColor systemYellowColor] colorWithAlphaComponent:0.55] setFill];
            NSRectFillUsingOperation([self frameOfCellAtColumn:ci row:row], NSCompositingOperationSourceOver);
        }
    }
    [super drawRow:row clipRect:clip];
}

- (void)mouseDown:(NSEvent*)e {
    NSPoint pt = [self convertPoint:e.locationInWindow fromView:nil];
    NSInteger row = [self rowAtPoint:pt], col = [self columnAtPoint:pt];
    id<SCParamTableDragTarget> t = _dragTarget;
    if (!t || row < 0 || col < 0 || e.clickCount > 1 || ![t dragCanStartRow:row column:col]) { [super mouseDown:e]; return; }

    [self.window makeFirstResponder:self];                       // finishes a cell that is being edited
    [self selectRowIndexes:[NSIndexSet indexSetWithIndex:(NSUInteger)row] byExtendingSelection:NO];
    const CGFloat startY = e.locationInWindow.y;
    CGFloat lastY = startY;
    BOOL dragging = NO;
    for (;;) {
        NSEvent* ev = [NSApp nextEventMatchingMask:(NSEventMaskLeftMouseDragged | NSEventMaskLeftMouseUp)
                                         untilDate:[NSDate distantFuture]
                                            inMode:NSEventTrackingRunLoopMode
                                           dequeue:YES];
        if (!ev || ev.type == NSEventTypeLeftMouseUp) break;
        const CGFloat y = ev.locationInWindow.y;
        if (!dragging) {
            if (fabs(y - startY) < 3) continue;                 // a plain click is not a drag
            dragging = YES;
            lastY = y;
            [t dragBeginRow:row];
            [[NSCursor resizeUpDownCursor] push];
            continue;
        }
        const double perUnit = (ev.modifierFlags & NSEventModifierFlagShift) ? 2000.0 : 200.0;   // pixels for 0 -> 1
        [t dragMoveBy:(y - lastY) / perUnit];
        lastY = y;
    }
    if (dragging) { [NSCursor pop]; [t dragEnd]; }
    else [t beginEditingViewRow:row column:col];
}
@end

// A number field that can also be dragged up/down with the mouse (used for "last id")
@interface SCDragField : NSTextField
@property (copy) void (^onDragBegin)(void);
@property (copy) void (^onDragStep)(NSInteger delta);
@property (copy) void (^onDragEnd)(void);
@end

@implementation SCDragField
- (void)mouseDown:(NSEvent*)e {
    if (!self.isEnabled || e.clickCount > 1 || !_onDragStep) { [super mouseDown:e]; return; }
    const CGFloat startY = e.locationInWindow.y;
    CGFloat lastY = startY;
    double accum = 0;
    BOOL dragging = NO;
    for (;;) {
        NSEvent* ev = [NSApp nextEventMatchingMask:(NSEventMaskLeftMouseDragged | NSEventMaskLeftMouseUp)
                                         untilDate:[NSDate distantFuture]
                                            inMode:NSEventTrackingRunLoopMode
                                           dequeue:YES];
        if (!ev || ev.type == NSEventTypeLeftMouseUp) break;
        const CGFloat y = ev.locationInWindow.y;
        if (!dragging) {
            if (fabs(y - startY) < 3) continue;                 // a plain click is not a drag
            dragging = YES;
            lastY = y;
            if (_onDragBegin) _onDragBegin();
            [[NSCursor resizeUpDownCursor] push];
            continue;
        }
        const double pxPerStep = (ev.modifierFlags & NSEventModifierFlagShift) ? 12.0 : 3.0;   // pixels for one id
        accum += (y - lastY);
        lastY = y;
        NSInteger steps = (NSInteger)(accum / pxPerStep);
        if (steps != 0) { accum -= (double)steps * pxPerStep; _onDragStep(steps); }
    }
    if (dragging) { [NSCursor pop]; if (_onDragEnd) _onDragEnd(); }
    else { [self.window makeFirstResponder:self]; [self selectText:nil]; }   // a plain click: type a number
}
@end

// Tab row: the wheel (vertical) or a sideways swipe scrolls the tabs from side to side
@interface SCTabScrollView : NSScrollView
@end
@implementation SCTabScrollView
- (void)scrollWheel:(NSEvent*)e {
    if (fabs(e.scrollingDeltaX) < fabs(e.scrollingDeltaY)) {
        NSClipView* clip = self.contentView;
        NSPoint o = clip.bounds.origin;
        CGFloat maxX = MAX(0.0, self.documentView.frame.size.width - clip.bounds.size.width);
        o.x = MIN(MAX(0.0, o.x - e.scrollingDeltaY * (e.hasPreciseScrollingDeltas ? 1.0 : 10.0)), maxX);
        [clip scrollToPoint:o];
        [self reflectScrolledClipView:clip];
    } else {
        [super scrollWheel:e];
    }
}
@end

// The content view of the main window: files dragged onto the window arrive here (the views on top of it do not take files).
@interface SCDropView : NSView
@property (copy) void (^onDrop)(NSArray<NSURL*>* urls);
@property (copy) void (^onHover)(BOOL on);
@end
@implementation SCDropView
- (instancetype)initWithFrame:(NSRect)f {
    self = [super initWithFrame:f];
    if (self) [self registerForDraggedTypes:@[NSPasteboardTypeFileURL]];
    return self;
}
- (NSDragOperation)draggingEntered:(id<NSDraggingInfo>)sender { if (self.onHover) self.onHover(YES); return NSDragOperationCopy; }
- (void)draggingExited:(id<NSDraggingInfo>)sender { if (self.onHover) self.onHover(NO); }
- (BOOL)prepareForDragOperation:(id<NSDraggingInfo>)sender { return YES; }
- (BOOL)performDragOperation:(id<NSDraggingInfo>)sender {
    if (self.onHover) self.onHover(NO);
    NSArray* urls = [sender.draggingPasteboard readObjectsForClasses:@[[NSURL class]]
                                                             options:@{ NSPasteboardURLReadingFileURLsOnlyKey: @YES }];
    if (urls.count == 0) return NO;
    void (^cb)(NSArray<NSURL*>*) = self.onDrop;
    dispatch_async(dispatch_get_main_queue(), ^{ if (cb) cb(urls); });      // after the drag is over
    return YES;
}
@end

// ---------- Installed plugins: scan the VST3 folders, cache the list ----------
// The list is cached in ~/Library/Application Support/SCmapper/installed.json (NOT in the Softube SCMaps folder).
static NSString* scSupportDir() {
    NSString* d = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Application Support/SCmapper"];
    [[NSFileManager defaultManager] createDirectoryAtPath:d withIntermediateDirectories:YES attributes:nil error:nil];
    return d;
}
static NSString* scInstalledFile() { return [scSupportDir() stringByAppendingPathComponent:@"installed.json"]; }

// Hidden mode: SCmapper --list <plugin.vst3> <out.json> writes the plugin names of one bundle (no plugin instance is made).
// It runs as its own process, so a plugin that crashes never takes the app with it.
static int scListMode(const char* bundlePath, const char* outPath) {
    @autoreleasepool {
        std::string err;
        auto module = VST3::Hosting::Module::create(std::string(bundlePath), err);
        NSMutableDictionary* out = [NSMutableDictionary dictionary];
        if (!module) {
            out[@"ok"] = @NO;
            out[@"error"] = [NSString stringWithUTF8String:("could not load: " + err).c_str()] ?: @"could not load";
        } else {
            NSMutableArray* arr = [NSMutableArray array];
            std::string fv = module->getFactory().info().vendor();
            for (auto& ci : module->getFactory().classInfos()) {
                if (ci.category() != "Audio Module Class") continue;
                std::string v = ci.vendor().empty() ? fv : ci.vendor();
                [arr addObject:@{ @"name": [NSString stringWithUTF8String:ci.name().c_str()] ?: @"",
                                  @"vendor": [NSString stringWithUTF8String:v.c_str()] ?: @"",
                                  @"version": [NSString stringWithUTF8String:ci.version().c_str()] ?: @"",
                                  @"cid": [NSString stringWithUTF8String:ci.ID().toString().c_str()] ?: @"" }];
            }
            out[@"ok"] = @YES; out[@"plugins"] = arr;
        }
        NSData* data = [NSJSONSerialization dataWithJSONObject:out options:0 error:nil];
        [data writeToFile:[NSString stringWithUTF8String:outPath] atomically:YES];
        fflush(stdout); fflush(stderr);
        _exit(0);                                   // skip the plugin's clean-up (some crash on unload)
    }
    return 0;
}

static NSArray<NSString*>* scVst3Bundles() {
    NSMutableArray* res = [NSMutableArray array];
    NSArray* tops = @[ @"/Library/Audio/Plug-Ins/VST3", [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Audio/Plug-Ins/VST3"] ];
    NSFileManager* fm = [NSFileManager defaultManager];
    for (NSString* top in tops) {
        NSDirectoryEnumerator* en = [fm enumeratorAtPath:top];
        NSString* rel;
        while ((rel = [en nextObject])) {
            if ([[rel pathExtension] caseInsensitiveCompare:@"vst3"] == NSOrderedSame) {
                [res addObject:[top stringByAppendingPathComponent:rel]];
                [en skipDescendants];
            }
        }
    }
    [res sortUsingComparator:^NSComparisonResult(NSString* a, NSString* b) {
        return [[a lastPathComponent] caseInsensitiveCompare:[b lastPathComponent]];
    }];
    return res;
}

// The plugins of a bundle from Contents/Resources/moduleinfo.json (fast, nothing is started). nil = there is none.
static NSArray* scModuleInfo(NSString* bundle) {
    NSString* f = [bundle stringByAppendingPathComponent:@"Contents/Resources/moduleinfo.json"];
    NSData* raw = [NSData dataWithContentsOfFile:f];
    if (!raw) return nil;
    NSString* txt = [[NSString alloc] initWithData:raw encoding:NSUTF8StringEncoding];
    if (!txt) return nil;
    NSRegularExpression* rx = [NSRegularExpression regularExpressionWithPattern:@",\\s*([}\\]])" options:0 error:nil];   // JSON5: trailing commas
    txt = [rx stringByReplacingMatchesInString:txt options:0 range:NSMakeRange(0, txt.length) withTemplate:@"$1"];
    id d = [NSJSONSerialization JSONObjectWithData:[txt dataUsingEncoding:NSUTF8StringEncoding] options:0 error:nil];
    if (![d isKindOfClass:[NSDictionary class]]) return nil;
    NSString* fv = [[[(NSDictionary*)d[@"Factory Info"] objectForKey:@"Vendor"] description] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]] ?: @"";
    NSMutableArray* res = [NSMutableArray array];
    for (id c in (NSArray*)d[@"Classes"]) {
        if (![c isKindOfClass:[NSDictionary class]]) continue;
        if (![[c objectForKey:@"Category"] isEqual:@"Audio Module Class"]) continue;
        NSString* v = [[c objectForKey:@"Vendor"] description];
        v = v.length ? [v stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]] : fv;
        [res addObject:@{ @"name": [[c objectForKey:@"Name"] description] ?: @"", @"vendor": v ?: @"",
                          @"version": [[c objectForKey:@"Version"] description] ?: @"",
                          @"cid": [[[c objectForKey:@"CID"] description] uppercaseString] ?: @"" }];
    }
    return res.count ? res : nil;
}

// Our own executable run with --list on one bundle, 20 s time limit. nil = failed.
static NSArray* scListViaProcess(NSString* bundle) {
    NSString* out = [NSTemporaryDirectory() stringByAppendingPathComponent:[NSString stringWithFormat:@"scmapper_list_%d.json", getpid()]];
    [[NSFileManager defaultManager] removeItemAtPath:out error:nil];
    NSTask* t = [NSTask new];
    t.executableURL = [NSURL fileURLWithPath:[[NSBundle mainBundle] executablePath]];
    t.arguments = @[ @"--list", bundle, out ];
    t.standardOutput = [NSFileHandle fileHandleWithNullDevice];
    t.standardError = [NSFileHandle fileHandleWithNullDevice];
    NSError* e = nil;
    if (![t launchAndReturnError:&e]) return nil;
    NSDate* end = [NSDate dateWithTimeIntervalSinceNow:20];
    while (t.isRunning && [end timeIntervalSinceNow] > 0) [NSThread sleepForTimeInterval:0.05];
    if (t.isRunning) { [t terminate]; return nil; }
    NSData* data = [NSData dataWithContentsOfFile:out];
    if (!data) return nil;
    id d = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    if (![d isKindOfClass:[NSDictionary class]] || ![d[@"ok"] boolValue]) return nil;
    NSArray* pl = d[@"plugins"];
    return pl.count ? pl : nil;
}

// Reads all installed VST3 plugins (only bundles that changed since the last scan). Returns the number of plugins;
// *bundleCount gets the number of .vst3 files. Safe to call from a background thread.
static NSInteger scScanInstalled(void (^progress)(NSInteger i, NSInteger n, NSString* name), NSInteger* bundleCount) {
    NSDictionary* oldRoot = nil;
    NSData* od = [NSData dataWithContentsOfFile:scInstalledFile()];
    if (od) oldRoot = [NSJSONSerialization JSONObjectWithData:od options:0 error:nil];
    NSDictionary* old = [oldRoot isKindOfClass:[NSDictionary class]] ? oldRoot[@"bundles"] : nil;
    NSMutableDictionary* nw = [NSMutableDictionary dictionary];
    NSArray* bundles = scVst3Bundles();
    NSInteger total = 0;
    for (NSInteger i = 0; i < (NSInteger)bundles.count; i++) {
        NSString* b = bundles[i];
        if (progress) progress(i, bundles.count, [b lastPathComponent]);
        NSDate* md = [[[NSFileManager defaultManager] attributesOfItemAtPath:b error:nil] fileModificationDate];
        if (!md) continue;
        NSNumber* mt = @([md timeIntervalSince1970]);
        NSDictionary* o = old[b];
        if ([o isKindOfClass:[NSDictionary class]] && [o[@"mtime"] doubleValue] == mt.doubleValue) { nw[b] = o; total += [o[@"plugins"] count]; continue; }
        NSArray* pl = scModuleInfo(b);
        if (!pl) pl = scListViaProcess(b);
        if (!pl) pl = @[ @{ @"name": [[b lastPathComponent] stringByDeletingPathExtension], @"vendor": @"", @"version": @"", @"cid": @"" } ];   // unreadable: listed by file name
        nw[b] = @{ @"mtime": mt, @"plugins": pl };
        total += pl.count;
    }
    NSData* data = [NSJSONSerialization dataWithJSONObject:@{ @"scanned": @([[NSDate date] timeIntervalSince1970]), @"bundles": nw } options:0 error:nil];
    [data writeToFile:scInstalledFile() atomically:YES];
    if (bundleCount) *bundleCount = (NSInteger)nw.count;
    return total;
}

// The plugins from the last scan: [{name, vendor, version, cid, bundle}], A-Z by name. Empty before the first scan.
static NSArray<NSDictionary*>* scInstalledPlugins() {
    NSData* d = [NSData dataWithContentsOfFile:scInstalledFile()];
    id root = d ? [NSJSONSerialization JSONObjectWithData:d options:0 error:nil] : nil;
    NSMutableArray* res = [NSMutableArray array];
    if (![root isKindOfClass:[NSDictionary class]]) return res;
    NSDictionary* bundles = root[@"bundles"];
    for (NSString* b in bundles) {
        for (NSDictionary* p in bundles[b][@"plugins"]) {
            NSMutableDictionary* m = [p mutableCopy]; m[@"bundle"] = b; [res addObject:m];
        }
    }
    [res sortUsingComparator:^NSComparisonResult(NSDictionary* a, NSDictionary* b) {
        NSComparisonResult r = [a[@"name"] caseInsensitiveCompare:b[@"name"]];
        return r != NSOrderedSame ? r : [a[@"vendor"] caseInsensitiveCompare:b[@"vendor"]];
    }];
    return res;
}

// ---------- Tick (check mark) in the plugin list: which plugins already have a map ----------
static NSString* scNormId(NSString* s) {                      // a plugin id with or without dashes -> 32 upper-case characters
    NSMutableString* o = [NSMutableString string];
    for (NSUInteger i = 0; i < s.length; i++) {
        unichar ch = [s characterAtIndex:i];
        if (ch < 128 && isalnum((int)ch)) [o appendFormat:@"%c", toupper((int)ch)];
    }
    return o;
}

// What the maps in the SCMaps folder say about their plugin. The files are read as text (so a map with a small JSON error
// still counts) and cached per file and modification time. Any number of maps per plugin, any file name.
//   ids   = the pluginId of every map
//   names = pluginName and displayName of the maps that have no pluginId (old maps)
static NSDictionary* scMapIndex() {
    static NSMutableDictionary* cache = nil;
    static NSRegularExpression *rxId, *rxPn, *rxDn, *rxCo;
    if (!cache) {
        cache = [NSMutableDictionary dictionary];
        rxId = [NSRegularExpression regularExpressionWithPattern:@"\"pluginId\"\\s*:\\s*\"([^\"]*)\"" options:0 error:nil];
        rxPn = [NSRegularExpression regularExpressionWithPattern:@"\"pluginName\"\\s*:\\s*\"([^\"]*)\"" options:0 error:nil];
        rxDn = [NSRegularExpression regularExpressionWithPattern:@"\"displayName\"\\s*:\\s*\"([^\"]*)\"" options:0 error:nil];
        rxCo = [NSRegularExpression regularExpressionWithPattern:@"\"collectionId\"\\s*:\\s*\"([^\"]*)\"" options:0 error:nil];
    }
    NSString* dir = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Application Support/Softube/SCMaps"];
    NSFileManager* fm = [NSFileManager defaultManager];
    NSMutableSet* ids = [NSMutableSet set];
    NSMutableSet* names = [NSMutableSet set];
    NSMutableArray* files = [NSMutableArray array];
    for (NSString* f in [fm contentsOfDirectoryAtPath:dir error:nil]) {
        if ([f.pathExtension caseInsensitiveCompare:@"json"] != NSOrderedSame) continue;
        NSString* path = [dir stringByAppendingPathComponent:f];
        NSDate* md = [[fm attributesOfItemAtPath:path error:nil] fileModificationDate];
        if (!md) continue;
        NSDictionary* hit = cache[path];
        if (!hit || ![hit[@"mt"] isEqualToDate:md]) {
            NSMutableDictionary* meta = [NSMutableDictionary dictionary];
            NSMutableArray* fids = [NSMutableArray array];
            NSMutableArray* fnames = [NSMutableArray array];
            NSString* txt = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:nil];
            if (txt) {
                NSRange all = NSMakeRange(0, txt.length);
                NSTextCheckingResult* m1;
                if ((m1 = [rxDn firstMatchInString:txt options:0 range:all])) meta[@"dn"] = [txt substringWithRange:[m1 rangeAtIndex:1]];
                if ((m1 = [rxPn firstMatchInString:txt options:0 range:all])) meta[@"pn"] = [txt substringWithRange:[m1 rangeAtIndex:1]];
                if ((m1 = [rxId firstMatchInString:txt options:0 range:all])) meta[@"pid"] = scNormId([txt substringWithRange:[m1 rangeAtIndex:1]]);
                if ((m1 = [rxCo firstMatchInString:txt options:0 range:all])) meta[@"coll"] = [txt substringWithRange:[m1 rangeAtIndex:1]];
                for (NSTextCheckingResult* m in [rxId matchesInString:txt options:0 range:all]) {
                    NSString* idn = scNormId([txt substringWithRange:[m rangeAtIndex:1]]);
                    if (idn.length) [fids addObject:idn];
                }
                if (fids.count == 0 || [f hasPrefix:@"SCMap"]) {      // old maps, and SCMap files (their pluginId is not a VST3 class id)
                    NSTextCheckingResult* pn = [rxPn firstMatchInString:txt options:0 range:all];
                    if (pn) [fnames addObject:[[[txt substringWithRange:[pn rangeAtIndex:1]] lastPathComponent] lowercaseString]];
                    NSTextCheckingResult* dn = [rxDn firstMatchInString:txt options:0 range:all];   // the first one is the map's own
                    if (dn) [fnames addObject:[[txt substringWithRange:[dn rangeAtIndex:1]] lowercaseString]];
                }
            }
            hit = @{ @"mt": md, @"ids": fids, @"names": fnames, @"meta": meta };
            cache[path] = hit;
        }
        [ids addObjectsFromArray:hit[@"ids"]];
        [names addObjectsFromArray:hit[@"names"]];
        [files addObject:@{ @"path": path, @"meta": hit[@"meta"] ?: @{} }];
    }
    return @{ @"ids": ids, @"names": names, @"files": files };
}

// The maps (.json files) in the SCMaps folder: [{name, vendor, path, file}], A-Z. SCMap files are listed; other SC... files are left out for now.
static NSArray<NSDictionary*>* scMapList() {
    NSDictionary* mi = scMapIndex();
    NSMutableDictionary* vendorById = [NSMutableDictionary dictionary];
    NSMutableDictionary* nameById = [NSMutableDictionary dictionary];
    for (NSDictionary* pl in scInstalledPlugins()) {
        NSString* idn = scNormId(pl[@"cid"] ?: @"");
        if (idn.length && [pl[@"vendor"] length]) vendorById[idn] = pl[@"vendor"];
        if (idn.length && [pl[@"name"] length]) nameById[idn] = pl[@"name"];
    }
    NSMutableArray* res = [NSMutableArray array];
    for (NSDictionary* f in mi[@"files"]) {
        NSString* path = f[@"path"];
        NSString* file = [path lastPathComponent];
        if ([file hasPrefix:@"SC"] && ![file hasPrefix:@"SCMap"]) continue;     // SCMap files are listed; other SC... files (.ssx plugins): later
        NSDictionary* m = f[@"meta"];
        if (!m[@"dn"] && !m[@"pn"] && !m[@"pid"]) continue;      // not a map
        // The plugin's real name (displayName is whatever the user chose, for example an x in front to sort it last in Console 1).
        NSString* real = (m[@"pid"] ? nameById[m[@"pid"]] : nil) ?: [m[@"pn"] lastPathComponent] ?: m[@"dn"] ?: [file stringByDeletingPathExtension];
        NSString* name = real;
        if ([m[@"dn"] length] && [m[@"dn"] caseInsensitiveCompare:real] != NSOrderedSame)
            name = [NSString stringWithFormat:@"%@  (%@)", real, m[@"dn"]];
        NSString* vendor = m[@"pid"] ? vendorById[m[@"pid"]] : nil;
        if (!vendor.length && [m[@"coll"] length]) {
            vendor = m[@"coll"];
            if ([vendor hasPrefix:@"SSX_COLLECTION_CONSOLE1_"]) vendor = [vendor substringFromIndex:24];
            vendor = [[vendor stringByReplacingOccurrencesOfString:@"_" withString:@" "] capitalizedString];
        }
        [res addObject:@{ @"name": name, @"vendor": vendor ?: @"", @"path": path, @"file": file }];
    }
    [res sortUsingComparator:^NSComparisonResult(NSDictionary* a, NSDictionary* b) {
        NSComparisonResult r = [a[@"name"] caseInsensitiveCompare:b[@"name"]];
        return r != NSOrderedSame ? r : [a[@"file"] caseInsensitiveCompare:b[@"file"]];
    }];
    return res;
}

// ---------- Left panel: the list of installed plugins ----------
// ---------- Backups: the version on disk is kept before a map is overwritten ----------
// ~/Library/Application Support/SCmapper/Backups/<file name>/<yyyyMMdd-HHmmss>.json (never in the Softube SCMaps folder).
static const NSInteger kBackupKeep = 20;
static NSString* scBackupDir(NSString* fileName) {
    NSString* d = [[scSupportDir() stringByAppendingPathComponent:@"Backups"] stringByAppendingPathComponent:fileName];
    [[NSFileManager defaultManager] createDirectoryAtPath:d withIntermediateDirectories:YES attributes:nil error:nil];
    return d;
}
static NSDateFormatter* scBackupStamp() {
    NSDateFormatter* df = [NSDateFormatter new];
    df.dateFormat = @"yyyyMMdd-HHmmss";
    df.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
    return df;
}
static void scBackupFile(NSString* path) {
    NSFileManager* fm = [NSFileManager defaultManager];
    if (![fm fileExistsAtPath:path]) return;
    NSString* dir = scBackupDir(path.lastPathComponent);
    NSString* dst = [dir stringByAppendingPathComponent:[[scBackupStamp() stringFromDate:[NSDate date]] stringByAppendingString:@".json"]];
    [fm removeItemAtPath:dst error:nil];
    [fm copyItemAtPath:path toPath:dst error:nil];
    NSArray* all = [[fm contentsOfDirectoryAtPath:dir error:nil] sortedArrayUsingSelector:@selector(compare:)];   // oldest first
    for (NSInteger i = 0; i < (NSInteger)all.count - kBackupKeep; i++) [fm removeItemAtPath:[dir stringByAppendingPathComponent:all[(NSUInteger)i]] error:nil];
}
// The backups of a map file, newest first (file names inside its Backups folder).
static NSArray<NSString*>* scBackupList(NSString* path) {
    NSString* dir = scBackupDir(path.lastPathComponent);
    NSMutableArray* res = [NSMutableArray array];
    for (NSString* f in [[NSFileManager defaultManager] contentsOfDirectoryAtPath:dir error:nil])
        if ([f.pathExtension isEqualToString:@"json"]) [res addObject:f];
    [res sortUsingSelector:@selector(compare:)];
    return [[res reverseObjectEnumerator] allObjects];
}
static BOOL scSameFolder(NSString* a, NSString* b) {
    return [[a stringByResolvingSymlinksInPath] isEqualToString:[b stringByResolvingSymlinksInPath]];
}

// ---------- Look (as in the C1 MIDI editor): dark window, rounded boxes ----------
static NSColor* scHex(int rgb) {
    return [NSColor colorWithSRGBRed:((rgb >> 16) & 255) / 255.0 green:((rgb >> 8) & 255) / 255.0 blue:(rgb & 255) / 255.0 alpha:1.0];
}
#define SC_PANEL scHex(0x222429)       // the boxes
#define SC_BG    scHex(0x1C1D21)       // the window
@interface SCBoxView : NSView
@end
@implementation SCBoxView
- (BOOL)isOpaque { return NO; }
- (void)drawRect:(NSRect)r {
    NSBezierPath* bg = [NSBezierPath bezierPathWithRoundedRect:self.bounds xRadius:10 yRadius:10];
    [SC_PANEL setFill];
    [bg fill];
}
@end

// A Console 1 control in the LEARN panel: a knob (or a button) with its name under it.
// free = grey, used = green with the id of the parameter, waiting = orange with a glow (it gets the next control that is moved),
// state 3 = an empty place of the hardware grid (only drawn faintly).
@interface SCKnobView : NSView
@property (copy) NSString* title;
@property (copy) NSString* idText;
@property (copy) NSString* name;            // the mapsTo value
@property (copy) NSString* shiftName;       // the mapsTo value while Shift is on (nil = none)
@property (assign) BOOL yellow;             // the Shift button of the panel
@property (assign) int state;
@property (assign) BOOL square;
@property (assign) BOOL small;
@property (copy) void (^onClick)(BOOL option);
@end
@implementation SCKnobView
- (BOOL)acceptsFirstMouse:(NSEvent*)e { return YES; }
- (void)setState:(int)st { _state = st; [self setNeedsDisplay:YES]; }
- (void)setIdText:(NSString*)t { _idText = [t copy]; [self setNeedsDisplay:YES]; }
- (void)mouseDown:(NSEvent*)e { if (self.onClick) self.onClick((e.modifierFlags & NSEventModifierFlagOption) != 0); }
- (void)drawRect:(NSRect)dirty {
    const NSRect b = self.bounds;
    const CGFloat labelH = self.title.length ? 14 : 0;
    const CGFloat d = MIN(b.size.width - 14, b.size.height - labelH - 8);
    NSColor *fill, *cap, *line, *ink, *labelColor;
    CGFloat lw;
    if (self.state == 2)      { fill = scHex(0xF2A65A); cap = scHex(0xE08A2E); line = scHex(0xFFFFFF); ink = scHex(0x1C1D21); labelColor = scHex(0xF2A65A); lw = 3.5; }
    else if (self.state == 1) { fill = scHex(0x1E6B58); cap = scHex(0x15493D); line = scHex(0x4FD1B5); ink = scHex(0xE9FFF9); labelColor = scHex(0xD8DAE0); lw = 3; }
    else if (self.state == 3) { fill = scHex(0x25272D); cap = scHex(0x25272D); line = scHex(0x33363D); ink = scHex(0x33363D); labelColor = scHex(0x33363D); lw = 1.5; }
    else                      { fill = scHex(0x30323A); cap = scHex(0x25272D); line = scHex(0x6A6E79); ink = scHex(0x8A8D96); labelColor = [NSColor secondaryLabelColor]; lw = 2; }
    if (self.yellow) {
        if (self.state == 2) { fill = scHex(0xFFD84A); cap = scHex(0xE9BE2B); line = scHex(0xFFFFFF); ink = scHex(0x1C1D21); labelColor = scHex(0xFFD84A); lw = 3.5; }
        else { fill = scHex(0x8C7625); cap = scHex(0x6E5C1B); line = scHex(0xC9AB3B); ink = scHex(0xFFE9A0); labelColor = scHex(0xC9AB3B); lw = 2.5; }
    }
    NSRect kr = NSMakeRect(NSMidX(b) - d / 2, labelH + 3, d, d);
    if (self.square) {
        const CGFloat kw = MIN(b.size.width - 14, d * 1.5), kh = d * 0.62;
        kr = NSMakeRect(NSMidX(b) - kw / 2, labelH + 3 + (d - kh) / 2, kw, kh);
    }
    if (self.state == 2) {                                           // a glow around the control that waits
        NSBezierPath* glow = self.square ? [NSBezierPath bezierPathWithRoundedRect:NSInsetRect(kr, -4, -4) xRadius:10 yRadius:10]
                                         : [NSBezierPath bezierPathWithOvalInRect:NSInsetRect(kr, -4, -4)];
        glow.lineWidth = 3;
        [[scHex(0xF2A65A) colorWithAlphaComponent:0.45] setStroke];
        [glow stroke];
    }
    NSBezierPath* path = self.square ? [NSBezierPath bezierPathWithRoundedRect:kr xRadius:7 yRadius:7] : [NSBezierPath bezierPathWithOvalInRect:kr];
    [fill setFill]; [path fill];
    path.lineWidth = lw; [line setStroke]; [path stroke];
    if (!self.square && self.state != 3) {                           // the cap of the knob
        NSBezierPath* c = [NSBezierPath bezierPathWithOvalInRect:NSInsetRect(kr, d * 0.2, d * 0.2)];
        [cap setFill]; [c fill];
    }
    NSString* inside = self.state == 1 ? (self.idText ?: @"") : (self.state == 2 ? @"..." : @"");
    if (inside.length) {
        NSDictionary* at = @{ NSFontAttributeName: [NSFont boldSystemFontOfSize:self.small ? 10 : 13], NSForegroundColorAttributeName: ink };
        const NSSize sz = [inside sizeWithAttributes:at];
        [inside drawAtPoint:NSMakePoint(NSMidX(kr) - sz.width / 2, NSMidY(kr) - sz.height / 2) withAttributes:at];
    }
    if (labelH > 0) {
        NSMutableParagraphStyle* ps = [NSMutableParagraphStyle new];
        ps.alignment = NSTextAlignmentCenter;
        ps.lineBreakMode = NSLineBreakByTruncatingTail;
        NSDictionary* la = @{ NSFontAttributeName: [NSFont systemFontOfSize:11 weight:self.state == 2 ? NSFontWeightSemibold : NSFontWeightRegular],
                              NSForegroundColorAttributeName: labelColor, NSParagraphStyleAttributeName: ps };
        [self.title drawInRect:NSMakeRect(0, 0, b.size.width, labelH) withAttributes:la];
    }
}
@end

// Where each Console 1 control sits on the hardware: 4 columns; the two middle columns are one half step higher than the outer ones.
// level = the row (0 = top); buttons sit between two columns, under the grid.
struct SCLearnSlot { const char* name; double col; double level; bool button; };
static const SCLearnSlot kLearnSlots[] = {
    {"IN_Low_Cut", 0, 0, false}, {"IN_High_Cut", 1, 0, false},
    {"SHAPE_Sustain", 0, 1, false}, {"SHAPE_Punch", 0, 2, false}, {"SHAPE_Gate", 1, 1, false}, {"SHAPE_GateRelease", 1, 2, false},
    {"SHAPE_HardGate", 0.5, 3.5, true},
    {"OUT_Drive", 2, 0, false}, {"OUT_Drive_Character", 3, 0, false},
    {"COMP_Attack", 2, 1, false}, {"COMP_Release", 2, 2, false}, {"COMP_Ratio", 3, 1, false}, {"COMP_Threshold", 3, 2, false},
    {"EQ_LF_Q", 0, 0, false}, {"EQ_LF_Freq", 0, 1, false}, {"EQ_LF_Gain", 0, 2, false},
    {"EQ_LMF_Q", 1, 0, false}, {"EQ_LMF_Freq", 1, 1, false}, {"EQ_LMF_Gain", 1, 2, false},
    {"EQ_HMF_Q", 2, 0, false}, {"EQ_HMF_Freq", 2, 1, false}, {"EQ_HMF_Gain", 2, 2, false},
    {"EQ_HF_Q", 3, 0, false}, {"EQ_HF_Freq", 3, 1, false}, {"EQ_HF_Gain", 3, 2, false},
    {"EQ_LF_Type", 0.5, 3.5, true}, {"EQ_HF_Type", 2.5, 3.5, true}
};

static bool scEndsWith(const std::string& s, const char* suf) {
    const size_t n = strlen(suf);
    return s.size() >= n && s.compare(s.size() - n, n, suf) == 0;
}
// "COMP_Ratio" -> "Ratio", "IN_Low_Cut" -> "Low Cut", "EQ_LMF_Freq" -> "Freq" (band = "LMF"), "EQ_LF_Type" -> "LF Type"
static std::string scLearnLabel(const std::string& n, std::string& band) {
    std::vector<std::string> parts;
    size_t st = 0;
    while (true) {
        size_t k = n.find('_', st);
        if (k == std::string::npos) { parts.push_back(n.substr(st)); break; }
        parts.push_back(n.substr(st, k - st));
        st = k + 1;
    }
    band.clear();
    if (parts.size() >= 3 && parts[0] == "EQ") {
        band = parts[1];
        return parts[2] == "Type" ? parts[1] + " Type" : parts[2];
    }
    std::string out;
    for (size_t i = parts.size() > 1 ? 1 : 0; i < parts.size(); ++i) { if (!out.empty()) out += " "; out += parts[i]; }
    return out;
}

@interface SCListTable : NSTableView
@end
@implementation SCListTable
- (void)highlightSelectionInClipRect:(NSRect)clip { scDrawOrangeSelection(self, clip); }
- (void)drawRow:(NSInteger)row clipRect:(NSRect)clip {           // the orange selection of the map list (the system highlight is switched off)
    if ([self isRowSelected:row]) {
        [[NSColor colorWithSRGBRed:0.949 green:0.651 blue:0.353 alpha:0.30] setFill];
        NSRectFillUsingOperation(NSIntersectionRect([self rectOfRow:row], clip), NSCompositingOperationSourceOver);
    }
    [super drawRow:row clipRect:clip];
}
@end

@interface SCPluginList : NSObject <NSTableViewDataSource, NSTableViewDelegate>
@property (strong) NSArray<NSDictionary*>* items;
@property (copy) void (^onPick)(NSDictionary* plugin);
@property (assign) NSTimeInterval ignoreBefore;     // a click made before this moment (systemUptime) is ignored
@end
@implementation SCPluginList
- (NSInteger)numberOfRowsInTableView:(NSTableView*)tv { return (NSInteger)self.items.count; }
- (id)tableView:(NSTableView*)tv objectValueForTableColumn:(NSTableColumn*)col row:(NSInteger)row {
    if (row < 0 || row >= (NSInteger)self.items.count) return @"";
    NSDictionary* p = self.items[(NSUInteger)row];
    if ([col.identifier isEqualToString:@"c"]) return [p[@"mapped"] boolValue] ? @"✓" : @"";
    return p[@"name"] ?: @"";
}
- (BOOL)tableView:(NSTableView*)tv shouldEditTableColumn:(NSTableColumn*)col row:(NSInteger)row { return NO; }
- (void)rowClicked:(NSTableView*)tv {
    NSEvent* ev = [NSApp currentEvent];
    if (ev && (ev.timestamp < self.ignoreBefore || ev.clickCount > 1)) return;     // queued up during loading, or the 2nd click of a double-click
    NSInteger r = tv.clickedRow;
    if (r < 0 || r >= (NSInteger)self.items.count) return;
    if (self.onPick) self.onPick(self.items[(NSUInteger)r]);
}
@end

@interface AppDelegate : NSObject <NSApplicationDelegate, NSTableViewDataSource, NSTableViewDelegate, NSTextFieldDelegate, NSWindowDelegate, NSSearchFieldDelegate, SCParamTableDragTarget>
@property (strong) NSWindow* window;
@property (strong) NSTextField* status;
@property (strong) NSButton* openPluginBtn;
@property (strong) NSButton* openJsonBtn;
@property (strong) NSButton* saveBtn;
@property (strong) NSTextField* vendorLabel;
@property (strong) NSTextField* nameLabel;
@property (strong) NSTextField* idLabel;
@property (strong) NSTableView* table;
@property (strong) NSTextField* mapNameField;
@property (strong) NSPopUpButton* mapTypePopup;
@property (strong) NSTextField* shortNameField;
@property (strong) NSTextField* displayNameField;
@property (strong) NSTextField* lastIdLabel;
@property (strong) NSTextField* lastIdField;
@property (strong) NSStepper* lastIdStepper;
@property (strong) NSPopUpButtonCell* mapsToCell;
@property (assign) NSInteger mapsToCellType;
@property (strong) NSPopUpButton* autoMakeupPopup;
@property (strong) NSTextField* collectionIdField;
@property (strong) NSButton* estimateCurvesCheck;
@property (strong) NSButton* estimateGrCheck;
@property (assign) BOOL startEditNow;
@property (strong) NSButton* fakeThresholdCheck;
@property (strong) NSTableView* meterTable;
@property (strong) NSTextField* meterLabel;
@property (strong) NSButton* meterAddBtn;
@property (strong) NSButton* meterDelBtn;
@property (strong) NSSearchField* filterField;
@property (strong) NSButton* guiBtn;
@property (strong) NSView* tabStrip;
@property (strong) NSScrollView* tabScroll;
@property (strong) NSButton* plusBtn;
@property (strong) NSButton* undoBtn;
@property (strong) NSButton* redoBtn;
@property (strong) NSButton* mapCopyBtn;
@property (strong) NSButton* mapPasteBtn;
@end

@implementation AppDelegate {
    std::vector<Entry> _entries;   // the first entry is the one shown in the table
    NSString* _filePath;           // path of the opened/saved .json file, nil for a new file
    std::string _savedSnapshot;    // the file text as it was when opened/saved
    BOOL _hasSnapshot;             // NO = a plugin has been opened but never saved
    NSInteger _cur;                // index of the map (tab) that is shown
    NSButton* _resetBtn;           // "Reset values to defaults..." under the Complete button
    NSButton* _learnBtn;           // "LEARN": opens a panel with the Console 1 controls of the mapType
    NSString* _vendorMaps;         // the vendor chosen in the maps list (kept while the app runs)
    NSString* _vendorPlugs;        // the vendor chosen in the installed-plugins list
    NSPanel* _learnPanel;
    NSMutableArray* _learnButtons;      // the SCKnobView controls of the panel
    id _learnObserver;                  // keeps the panel at the app's right edge when the window is resized
    NSTextField* _learnBanner;          // tells what the panel waits for
    BOOL _learnShift;                   // Shift is on in the panel: the controls are the _Shift ones (same places on the hardware)
    CGFloat _learnScale;                // the size the user gave the panel (1 = the layout size), kept while the app runs
    CGFloat _learnLogicalW;
    SCKnobView* _learnShiftBtn;         // the yellow Shift button of the panel
    NSTimeInterval _learnArmedAt;       // when a control was picked (a plugin's own parameter chatter right after that is ignored)
    NSString* _learnArmed;         // the mapsTo choice that waits for a control to be moved in the plugin window
    BOOL _learnHasPos;             // keep the panel where the user put it when it is rebuilt
    NSPoint _learnTopLeft;
    NSButton* _completeBtn;        // "Complete from plugin..." next to Save; only visible while parameters are incomplete
    NSArray<NSURL*>* _pendingOpenURLs;   // files the Finder / Dock asked for before the window existed
    NSString* _dropPrevStatus;           // the status text from before a file was dragged over the window
    void (^_fixCompleteBlock)(void);   // what "Complete from plugin..." does in the fix editor (the editor stays open)
    BOOL _noParamIdOk;             // the opened file is a SCMap... file: it may leave out paramId
    Entry _pluginDefaults;         // the plugin's own values, as read when the plugin was opened
    BOOL _hasPluginDefaults;       // NO when a .json file was opened
    std::map<unsigned long long, double> _defPid;   // the plugin's default value per paramId (for the orange values)
    std::map<long long, double> _defId;             // ... and per id
    std::string _defPluginId;                       // the plugin these defaults belong to (empty = none known)
    Entry _clip;                   // "Copy map" clipboard
    BOOL _hasClip;
    std::vector<Snapshot> _history;   // undo/redo: [0] = as opened, every change adds one
    NSInteger _hpos;                  // index in _history of the state that is shown
    NSString* _pluginPath;            // the .vst3 that was opened (nil when a .json was opened)
    int _pluginClass;                 // which plugin inside that file
    NSString* _guiLocatedId;          // pluginId that _pluginPath was found for (only when a .json is open)
    std::vector<Param> _extParams;    // the plugin's own parameters (only when a .json is open, the plugin GUI was opened and the file matches the plugin)
    std::string _extPluginId;
    GuiSession* _gui;                 // the live plugin instance behind the GUI window (nullptr = no GUI open)
    NSWindow* _guiWindow;
    NSView* _guiHost;
    BOOL _guiEditPending;             // a value was changed in the plugin GUI and is not yet an undo step
    BOOL _guiInResize;
    BOOL _guiFlushScheduled;          // a table refresh after a GUI change is already planned
    size_t _guiLastIdx;               // the parameter that was moved last in the GUI
    NSMutableIndexSet* _guiDirty;     // parameters whose value changed in the GUI since the table was refreshed
    BOOL _guiSyncing;                 // the app itself is moving values in the plugin GUI
    NSInteger _dragRow;               // real parameter row of a value that is being dragged
    NSInteger _dragViewRow;
    BOOL _dragChanged;
    BOOL _lastIdDragChanged;
    std::string _baseKey;             // stateKey of the state that is shown
    NSTextField* _helpLabel;          // help line at the top
    NSButton* _helpBtn;               // "?" switches the help line on/off
    NSMapTable* _helpTexts;           // view -> help text
    BOOL _helpOn;
    NSString* _helpLast;
    id _helpMonitor;
    NSButton* _restoreBtn;            // "Restore from backup..." under Save
    BOOL _quitConfirmed;              // the user has already chosen "Quit without saving" when the window was closed
    BOOL _saveAsAsked;                // Save As... was chosen (the next save asks for a name)
    BOOL _scanning;                   // plugin scan running
    SCPluginList* _plList;            // left panel: installed plugins
    NSTableView* _plTable;
    NSSearchField* _plSearch;
    NSPopUpButton* _plVendor;
    NSButton* _plScanBtn;
    NSTextField* _plTitle;
    BOOL _plMode;                     // NO = list of maps, YES = list of installed plugins (Load plugin...)
    NSScrollView* _plScroll;
    NSButton* _plLoadBtn;             // Load plugin... / Cancel
    NSButton* _plJsonBtn;             // Open JSON... / Find in Finder...
    NSButton* _plFolderBtn;           // Show maps folder (the maps list only; the plugin list has Scan for plugins in the same place)
}

- (void)applicationDidFinishLaunching:(NSNotification*)n {
    const CGFloat W = 1690, H = 900;
    _window = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, W, H)
                                          styleMask:(NSWindowStyleMaskTitled | NSWindowStyleMaskClosable |
                                                     NSWindowStyleMaskMiniaturizable | NSWindowStyleMaskResizable)
                                            backing:NSBackingStoreBuffered
                                              defer:NO];
    _window.title = @"SCmapper";
    _window.delegate = self;                                    // windowShouldClose: asks about unsaved changes
    _window.minSize = NSMakeSize(960, 380);
    [_window center];
    SCDropView* dropView = [[SCDropView alloc] initWithFrame:NSMakeRect(0, 0, W, H)];
    __weak AppDelegate* wself = self;
    dropView.onDrop = ^(NSArray<NSURL*>* urls) { [wself handleDroppedFiles:urls]; };
    dropView.onHover = ^(BOOL on) {
        AppDelegate* ss = wself;
        if (!ss) return;
        if (on) { ss->_dropPrevStatus = ss->_status.stringValue; [ss setStatusText:@"Release to open the .json file."]; }
        else if (ss->_dropPrevStatus) { [ss setStatusText:ss->_dropPrevStatus]; ss->_dropPrevStatus = nil; }
    };
    _window.contentView = dropView;
    NSView* c = _window.contentView;

    _openPluginBtn = [NSButton buttonWithTitle:@"Open plugin..." target:self action:@selector(openPlugin:)];
    _openPluginBtn.frame = NSMakeRect(20, H - 66, 140, 32);   // align30
    _openPluginBtn.autoresizingMask = NSViewMinYMargin;
    [c addSubview:_openPluginBtn];

    _openJsonBtn = [NSButton buttonWithTitle:@"Open JSON..." target:self action:@selector(openJson:)];
    _openJsonBtn.frame = NSMakeRect(170, H - 66, 140, 32);
    _openJsonBtn.autoresizingMask = NSViewMinYMargin;
    [c addSubview:_openJsonBtn];

    _guiBtn = [NSButton buttonWithTitle:@"Open plugin GUI" target:self action:@selector(toggleGui:)];
    _guiBtn.frame = NSMakeRect(20, H - 66, 150, 32);
    _guiBtn.autoresizingMask = NSViewMinYMargin;
    _guiBtn.enabled = NO;
    [c addSubview:_guiBtn];

    _learnBtn = [NSButton buttonWithTitle:@"LEARN" target:self action:@selector(toggleLearn:)];
    _learnBtn.frame = NSMakeRect(180, H - 66, 110, 32);
    _learnBtn.autoresizingMask = NSViewMinYMargin;
    _learnBtn.enabled = NO;
    [c addSubview:_learnBtn];

    _saveBtn = [NSButton buttonWithTitle:@"Save..." target:self action:@selector(save:)];
    _saveBtn.frame = NSMakeRect(W - 20 - 120, H - 66, 120, 32);
    _saveBtn.autoresizingMask = NSViewMinXMargin | NSViewMinYMargin;
    _saveBtn.enabled = NO;
    [c addSubview:_saveBtn];

    _completeBtn = [NSButton buttonWithTitle:@"Complete from plugin..." target:self action:@selector(completeFromPlugin:)];
    _completeBtn.controlSize = NSControlSizeSmall;
    _completeBtn.font = [NSFont systemFontOfSize:11];
    _completeBtn.frame = NSMakeRect(W - 486, H - 117, 150, 22);   // align31
    _completeBtn.autoresizingMask = NSViewMinXMargin | NSViewMinYMargin;
    _completeBtn.hidden = YES;
    [c addSubview:_completeBtn];

    _resetBtn = [NSButton buttonWithTitle:@"Reset values to defaults..." target:self action:@selector(resetValuesToPlugin:)];
    _resetBtn.controlSize = NSControlSizeSmall;
    _resetBtn.font = [NSFont systemFontOfSize:11];
    _resetBtn.frame = NSMakeRect(W - 20 - 150, H - 117, 150, 22);
    _resetBtn.autoresizingMask = NSViewMinXMargin | NSViewMinYMargin;
    _resetBtn.enabled = NO;
    [c addSubview:_resetBtn];

    _restoreBtn = [NSButton buttonWithTitle:@"Restore from backup..." target:self action:@selector(restoreBackup:)];
    _restoreBtn.controlSize = NSControlSizeSmall;
    _restoreBtn.font = [NSFont systemFontOfSize:11];
    _restoreBtn.frame = NSMakeRect(W - 328, H - 117, 150, 22);
    _restoreBtn.autoresizingMask = NSViewMinXMargin | NSViewMinYMargin;
    _restoreBtn.enabled = NO;
    [c addSubview:_restoreBtn];


    NSImage* undoImg = nil;
    NSImage* redoImg = nil;
    if (@available(macOS 11.0, *)) {
        undoImg = [NSImage imageWithSystemSymbolName:@"arrow.counterclockwise" accessibilityDescription:@"Undo"];
        redoImg = [NSImage imageWithSystemSymbolName:@"arrow.clockwise" accessibilityDescription:@"Redo"];
    }
    _undoBtn = undoImg ? [NSButton buttonWithImage:undoImg target:self action:@selector(undoChange:)]
                       : [NSButton buttonWithTitle:@"\u21BA" target:self action:@selector(undoChange:)];
    _redoBtn = redoImg ? [NSButton buttonWithImage:redoImg target:self action:@selector(redoChange:)]
                       : [NSButton buttonWithTitle:@"\u21BB" target:self action:@selector(redoChange:)];
    _undoBtn.frame = NSMakeRect(W - 20 - 120 - 8 - 36 - 4 - 36, H - 66, 36, 32);
    _redoBtn.frame = NSMakeRect(W - 20 - 120 - 8 - 36, H - 66, 36, 32);
    for (NSButton* ub in @[_undoBtn, _redoBtn]) {
        ub.bezelStyle = NSBezelStyleRounded;
        ub.autoresizingMask = NSViewMinXMargin | NSViewMinYMargin;
        ub.enabled = NO;
        [c addSubview:ub];
    }

    _vendorLabel = [NSTextField labelWithString:@""];
    _vendorLabel.frame = NSMakeRect(20, H - 90, W - 360, 18);
    _vendorLabel.font = [NSFont systemFontOfSize:13];
    _vendorLabel.textColor = [NSColor secondaryLabelColor];
    _vendorLabel.lineBreakMode = NSLineBreakByTruncatingTail;
    _vendorLabel.selectable = YES;
    _vendorLabel.autoresizingMask = NSViewWidthSizable | NSViewMinYMargin;
    [c addSubview:_vendorLabel];

    _nameLabel = [NSTextField labelWithString:@"No plugin or file loaded"];
    _nameLabel.frame = NSMakeRect(20, H - 118, W - 520, 24);
    _nameLabel.font = [NSFont boldSystemFontOfSize:17];
    _nameLabel.lineBreakMode = NSLineBreakByTruncatingTail;
    _nameLabel.selectable = YES;
    _nameLabel.autoresizingMask = NSViewWidthSizable | NSViewMinYMargin;
    [c addSubview:_nameLabel];

    _idLabel = [NSTextField labelWithString:@""];
    _idLabel.frame = NSMakeRect(20, H - 130, W - 360, 20);
    _idLabel.font = [NSFont monospacedSystemFontOfSize:12 weight:NSFontWeightRegular];
    _idLabel.textColor = [NSColor secondaryLabelColor];
    _idLabel.lineBreakMode = NSLineBreakByTruncatingTail;
    _idLabel.selectable = YES;
    _idLabel.autoresizingMask = NSViewWidthSizable | NSViewMinYMargin;
    [c addSubview:_idLabel];

    // Right-hand panel (not part of the table)
    const CGFloat panelW = 300, panelX = W - 20 - panelW;
    const CGFloat panelDy = 85;      // the whole right-hand panel starts at the height of the table
    _lastIdLabel = [NSTextField labelWithString:@"last id"];
    _lastIdLabel.frame = NSMakeRect(panelX, H - 80 - panelDy, panelW, 17);
    _lastIdLabel.font = [NSFont boldSystemFontOfSize:12];
    _lastIdLabel.autoresizingMask = NSViewMinXMargin | NSViewMinYMargin;
    [c addSubview:_lastIdLabel];

    SCDragField* lastIdDrag = [[SCDragField alloc] initWithFrame:NSMakeRect(panelX, H - 106 - panelDy, panelW - 24, 24)];
    lastIdDrag.bezeled = YES;
    lastIdDrag.bezelStyle = NSTextFieldSquareBezel;
    lastIdDrag.drawsBackground = YES;
    lastIdDrag.editable = YES;
    lastIdDrag.selectable = YES;
    lastIdDrag.stringValue = @"";
    __weak AppDelegate* weakSelf = self;
    lastIdDrag.onDragBegin = ^{ [weakSelf lastIdDragBegin]; };
    lastIdDrag.onDragStep = ^(NSInteger d) { [weakSelf lastIdDragStep:d]; };
    lastIdDrag.onDragEnd = ^{ [weakSelf lastIdDragEnd]; };
    _lastIdField = lastIdDrag;
    _lastIdField.delegate = self;
    _lastIdField.enabled = NO;
    _lastIdField.autoresizingMask = NSViewMinXMargin | NSViewMinYMargin;
    [c addSubview:_lastIdField];

    _lastIdStepper = [[NSStepper alloc] initWithFrame:NSMakeRect(panelX + panelW - 19, H - 108 - panelDy, 19, 27)];
    _lastIdStepper.minValue = 0;
    _lastIdStepper.maxValue = 0;
    _lastIdStepper.increment = 1;
    _lastIdStepper.valueWraps = NO;
    _lastIdStepper.target = self;
    _lastIdStepper.action = @selector(lastIdStepped:);
    _lastIdStepper.enabled = NO;
    _lastIdStepper.autoresizingMask = NSViewMinXMargin | NSViewMinYMargin;
    [c addSubview:_lastIdStepper];

    NSTextField* mnLabel = [NSTextField labelWithString:@"mapName"];
    mnLabel.frame = NSMakeRect(panelX, H - 134 - panelDy, panelW, 17);
    mnLabel.font = [NSFont boldSystemFontOfSize:12];
    mnLabel.autoresizingMask = NSViewMinXMargin | NSViewMinYMargin;
    [c addSubview:mnLabel];

    _mapNameField = [NSTextField textFieldWithString:@"Default"];
    _mapNameField.frame = NSMakeRect(panelX, H - 160 - panelDy, panelW, 24);
    _mapNameField.delegate = self;
    _mapNameField.enabled = NO;
    _mapNameField.autoresizingMask = NSViewMinXMargin | NSViewMinYMargin;
    [c addSubview:_mapNameField];

    NSTextField* mtLabel = [NSTextField labelWithString:@"mapType"];
    mtLabel.frame = NSMakeRect(panelX, H - 194 - panelDy, panelW, 17);
    mtLabel.font = [NSFont boldSystemFontOfSize:12];
    mtLabel.autoresizingMask = NSViewMinXMargin | NSViewMinYMargin;
    [c addSubview:mtLabel];

    _mapTypePopup = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(panelX, H - 222 - panelDy, panelW, 26) pullsDown:NO];
    [_mapTypePopup addItemsWithTitles:mapTypeTitles()];
    [_mapTypePopup selectItemAtIndex:kDefaultMapTypeIndex];
    _mapTypePopup.target = self;
    _mapTypePopup.action = @selector(mapTypeChanged:);
    _mapTypePopup.enabled = NO;
    _mapTypePopup.autoresizingMask = NSViewMinXMargin | NSViewMinYMargin;
    [c addSubview:_mapTypePopup];

    NSTextField* dnLabel = [NSTextField labelWithString:@"displayName"];
    dnLabel.frame = NSMakeRect(panelX, H - 256 - panelDy, panelW, 17);
    dnLabel.font = [NSFont boldSystemFontOfSize:12];
    dnLabel.autoresizingMask = NSViewMinXMargin | NSViewMinYMargin;
    [c addSubview:dnLabel];

    _displayNameField = [NSTextField textFieldWithString:@""];
    _displayNameField.frame = NSMakeRect(panelX, H - 282 - panelDy, panelW, 24);
    _displayNameField.delegate = self;
    _displayNameField.enabled = NO;
    _displayNameField.autoresizingMask = NSViewMinXMargin | NSViewMinYMargin;
    [c addSubview:_displayNameField];

    NSTextField* snLabel = [NSTextField labelWithString:@"displayNameShort"];
    snLabel.frame = NSMakeRect(panelX, H - 318 - panelDy, panelW, 17);
    snLabel.font = [NSFont boldSystemFontOfSize:12];
    snLabel.autoresizingMask = NSViewMinXMargin | NSViewMinYMargin;
    [c addSubview:snLabel];

    _shortNameField = [NSTextField textFieldWithString:@""];
    _shortNameField.frame = NSMakeRect(panelX, H - 344 - panelDy, panelW, 24);
    _shortNameField.delegate = self;
    _shortNameField.enabled = NO;
    _shortNameField.autoresizingMask = NSViewMinXMargin | NSViewMinYMargin;
    [c addSubview:_shortNameField];

    NSTextField* amLabel = [NSTextField labelWithString:@"autoMakeup"];
    amLabel.frame = NSMakeRect(panelX, H - 380 - panelDy, panelW, 17);
    amLabel.font = [NSFont boldSystemFontOfSize:12];
    amLabel.autoresizingMask = NSViewMinXMargin | NSViewMinYMargin;
    [c addSubview:amLabel];

    _autoMakeupPopup = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(panelX, H - 408 - panelDy, panelW, 26) pullsDown:NO];
    [_autoMakeupPopup addItemWithTitle:@""];
    for (NSInteger k = 0; k < kAutoMakeupCount; ++k)
        [_autoMakeupPopup addItemWithTitle:[NSString stringWithUTF8String:kAutoMakeupValues[k]]];
    [_autoMakeupPopup selectItemAtIndex:0];
    _autoMakeupPopup.target = self;
    _autoMakeupPopup.action = @selector(autoMakeupChanged:);
    _autoMakeupPopup.enabled = NO;
    _autoMakeupPopup.autoresizingMask = NSViewMinXMargin | NSViewMinYMargin;
    [c addSubview:_autoMakeupPopup];

    NSTextField* ciLabel = [NSTextField labelWithString:@"collectionId"];
    ciLabel.frame = NSMakeRect(panelX, H - 442 - panelDy, panelW, 17);
    ciLabel.font = [NSFont boldSystemFontOfSize:12];
    ciLabel.autoresizingMask = NSViewMinXMargin | NSViewMinYMargin;
    [c addSubview:ciLabel];

    _collectionIdField = [NSTextField textFieldWithString:@""];
    _collectionIdField.frame = NSMakeRect(panelX, H - 468 - panelDy, panelW, 24);
    _collectionIdField.placeholderString = @"added after SSX_COLLECTION_CONSOLE1_";
    _collectionIdField.delegate = self;
    _collectionIdField.enabled = NO;
    _collectionIdField.autoresizingMask = NSViewMinXMargin | NSViewMinYMargin;
    [c addSubview:_collectionIdField];

    _estimateCurvesCheck = [NSButton checkboxWithTitle:@"estimateDisplayCurves" target:self action:@selector(estimateChanged:)];
    _estimateCurvesCheck.frame = NSMakeRect(panelX, H - 508 - panelDy, panelW, 20);
    _estimateCurvesCheck.enabled = NO;
    _estimateCurvesCheck.autoresizingMask = NSViewMinXMargin | NSViewMinYMargin;
    [c addSubview:_estimateCurvesCheck];

    _estimateGrCheck = [NSButton checkboxWithTitle:@"estimateGrMeter" target:self action:@selector(estimateChanged:)];
    _estimateGrCheck.frame = NSMakeRect(panelX, H - 534 - panelDy, panelW, 20);
    _estimateGrCheck.enabled = NO;
    _estimateGrCheck.autoresizingMask = NSViewMinXMargin | NSViewMinYMargin;
    [c addSubview:_estimateGrCheck];

    _fakeThresholdCheck = [NSButton checkboxWithTitle:@"FakeThreshold" target:self action:@selector(fakeThresholdChanged:)];
    _fakeThresholdCheck.frame = NSMakeRect(panelX, H - 560 - panelDy, panelW, 20);
    _fakeThresholdCheck.enabled = NO;
    _fakeThresholdCheck.autoresizingMask = NSViewMinXMargin | NSViewMinYMargin;
    [c addSubview:_fakeThresholdCheck];

    // meters list (name editable, add/delete, one "mapsTo" checkbox) - only editable for Comp and Shape
    _meterLabel = [NSTextField labelWithString:@"meters"];
    _meterLabel.frame = NSMakeRect(panelX, 206, panelW, 17);
    _meterLabel.font = [NSFont systemFontOfSize:12 weight:NSFontWeightMedium];
    _meterLabel.autoresizingMask = NSViewMinXMargin | NSViewMinYMargin;
    [c addSubview:_meterLabel];

    NSScrollView* mScroll = [[NSScrollView alloc] initWithFrame:NSMakeRect(panelX, 86, panelW, 116)];
    mScroll.hasVerticalScroller = YES;
    mScroll.borderType = NSBezelBorder;
    mScroll.autoresizingMask = NSViewMinXMargin | NSViewMinYMargin;
    _meterTable = [[NSTableView alloc] initWithFrame:mScroll.bounds];
    _meterTable.rowHeight = 20;
    _meterTable.allowsMultipleSelection = NO;
    NSTableColumn* mcCheck = [[NSTableColumn alloc] initWithIdentifier:@"mCheck"];
    mcCheck.title = @"";
    mcCheck.width = 24; mcCheck.minWidth = 24; mcCheck.maxWidth = 24;
    NSButtonCell* bc = [[NSButtonCell alloc] init];
    [bc setButtonType:NSButtonTypeSwitch];
    bc.title = @"";
    bc.controlSize = NSControlSizeSmall;
    mcCheck.dataCell = bc;
    mcCheck.editable = YES;
    NSTableColumn* mcId = [[NSTableColumn alloc] initWithIdentifier:@"mId"];
    mcId.title = @"id";
    mcId.width = 36; mcId.minWidth = 30;
    mcId.editable = NO;
    NSTableColumn* mcName = [[NSTableColumn alloc] initWithIdentifier:@"mName"];
    mcName.title = @"name";
    mcName.width = panelW - 24 - 36 - 20; mcName.minWidth = 60;
    mcName.editable = YES;
    [_meterTable addTableColumn:mcCheck];
    [_meterTable addTableColumn:mcId];
    [_meterTable addTableColumn:mcName];
    _meterTable.dataSource = self;
    _meterTable.delegate = self;
    mScroll.documentView = _meterTable;
    [c addSubview:mScroll];

    _meterAddBtn = [NSButton buttonWithTitle:@"Add meter" target:self action:@selector(addMeter:)];
    _meterAddBtn.frame = NSMakeRect(panelX, 54, 100, 26);
    _meterAddBtn.autoresizingMask = NSViewMinXMargin | NSViewMinYMargin;
    [c addSubview:_meterAddBtn];
    _meterDelBtn = [NSButton buttonWithTitle:@"Delete meter" target:self action:@selector(deleteMeter:)];
    _meterDelBtn.frame = NSMakeRect(panelX + 108, 54, 110, 26);
    _meterDelBtn.autoresizingMask = NSViewMinXMargin | NSViewMinYMargin;
    [c addSubview:_meterDelBtn];

    NSScrollView* scroll = [[NSScrollView alloc] initWithFrame:NSMakeRect(20, 52, W - 364, H - 232)];
    scroll.hasVerticalScroller = YES;
    scroll.borderType = NSBezelBorder;
    scroll.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;

    SCParamTable* paramTable = [[SCParamTable alloc] initWithFrame:scroll.bounds];
    paramTable.dragTarget = self;
    _table = paramTable;
    _table.usesAlternatingRowBackgroundColors = YES;
    _table.columnAutoresizingStyle = NSTableViewUniformColumnAutoresizingStyle;
    _table.selectionHighlightStyle = NSTableViewSelectionHighlightStyleNone;
    _table.focusRingType = NSFocusRingTypeNone;
    scroll.focusRingType = NSFocusRingTypeNone;

    NSTableColumn* cId = [[NSTableColumn alloc] initWithIdentifier:@"id"];
    cId.title = @"id";
    cId.width = 50;
    cId.minWidth = 50;
    cId.resizingMask = NSTableColumnUserResizingMask;
    cId.editable = NO;
    [(NSCell*)cId.dataCell setEditable:NO];

    NSTableColumn* cName = [[NSTableColumn alloc] initWithIdentifier:@"name"];
    cName.title = @"name";
    cName.width = 150;
    cName.minWidth = 100;
    cName.resizingMask = NSTableColumnAutoresizingMask | NSTableColumnUserResizingMask;
    cName.editable = NO;
    [(NSCell*)cName.dataCell setEditable:NO];

    NSTableColumn* cValue = [[NSTableColumn alloc] initWithIdentifier:@"value"];
    cValue.title = @"value";
    cValue.width = 80;
    cValue.minWidth = 80;
    cValue.resizingMask = NSTableColumnUserResizingMask;
    cValue.editable = YES;
    [(NSCell*)cValue.dataCell setEditable:YES];

    NSTableColumn* cDisp = [[NSTableColumn alloc] initWithIdentifier:@"displayName"];
    cDisp.title = @"displayName";
    cDisp.width = 110;
    cDisp.minWidth = 90;
    cDisp.resizingMask = NSTableColumnUserResizingMask;
    cDisp.editable = YES;
    [(NSCell*)cDisp.dataCell setEditable:YES];

    NSTableColumn* cKnob = [[NSTableColumn alloc] initWithIdentifier:@"knobMode"];
    cKnob.title = @"knobMode";
    cKnob.width = 150;
    cKnob.minWidth = 130;
    cKnob.resizingMask = NSTableColumnUserResizingMask;
    NSPopUpButtonCell* pop = [[NSPopUpButtonCell alloc] initTextCell:@"" pullsDown:NO];
    pop.controlSize = NSControlSizeSmall;
    pop.font = [NSFont systemFontOfSize:[NSFont smallSystemFontSize]];
    [pop addItemsWithTitles:knobMenuTitles()];
    pop.editable = YES;
    cKnob.dataCell = pop;
    cKnob.editable = YES;

    NSTableColumn* cSet = [[NSTableColumn alloc] initWithIdentifier:@"setValueForDisplay"];
    cSet.title = @"setValueForDisplay";
    cSet.width = 130;
    cSet.minWidth = 120;
    cSet.resizingMask = NSTableColumnUserResizingMask;
    NSPopUpButtonCell* popSet = [[NSPopUpButtonCell alloc] initTextCell:@"" pullsDown:NO];
    popSet.controlSize = NSControlSizeSmall;
    popSet.font = [NSFont systemFontOfSize:[NSFont smallSystemFontSize]];
    [popSet addItemsWithTitles:@[@"", @"0.0", @"1.0", @"Enter own value..."]];
    popSet.editable = YES;
    cSet.dataCell = popSet;
    cSet.editable = YES;

    NSTableColumn* cGuiQ = [[NSTableColumn alloc] initWithIdentifier:@"guiQuantization"];
    cGuiQ.title = @"guiQuantization";
    cGuiQ.width = 100;
    cGuiQ.minWidth = 90;
    cGuiQ.resizingMask = NSTableColumnUserResizingMask;
    cGuiQ.editable = YES;
    [(NSCell*)cGuiQ.dataCell setEditable:YES];

    NSTableColumn* cPType = [[NSTableColumn alloc] initWithIdentifier:@"paramType"];
    cPType.title = @"Parameter Type";
    cPType.width = 130;
    cPType.minWidth = 90;
    cPType.resizingMask = NSTableColumnUserResizingMask;
    cPType.editable = NO;
    [(NSCell*)cPType.dataCell setEditable:NO];

    NSTableColumn* cMin = [[NSTableColumn alloc] initWithIdentifier:@"minValue"];
    cMin.title = @"minValue";
    cMin.width = 80;
    cMin.minWidth = 70;
    cMin.resizingMask = NSTableColumnUserResizingMask;
    cMin.editable = YES;
    [(NSCell*)cMin.dataCell setEditable:YES];

    NSTableColumn* cMax = [[NSTableColumn alloc] initWithIdentifier:@"maxValue"];
    cMax.title = @"maxValue";
    cMax.width = 80;
    cMax.minWidth = 70;
    cMax.resizingMask = NSTableColumnUserResizingMask;
    cMax.editable = YES;
    [(NSCell*)cMax.dataCell setEditable:YES];

    NSTableColumn* cMaps = [[NSTableColumn alloc] initWithIdentifier:@"mapsTo"];
    cMaps.title = @"mapsTo";
    cMaps.width = 190;
    cMaps.minWidth = 150;
    cMaps.resizingMask = NSTableColumnUserResizingMask;
    _mapsToCell = [[NSPopUpButtonCell alloc] initTextCell:@"" pullsDown:NO];
    _mapsToCell.controlSize = NSControlSizeSmall;
    _mapsToCell.font = [NSFont systemFontOfSize:[NSFont smallSystemFontSize]];
    _mapsToCell.menu.autoenablesItems = NO;
    _mapsToCell.editable = YES;
    _mapsToCellType = -2;                      // the menu is built the first time it is needed
    cMaps.dataCell = _mapsToCell;
    cMaps.editable = YES;

    _table.rowHeight = 22;
    _table.style = NSTableViewStyleFullWidth;        // no extra side padding
    _table.intercellSpacing = NSMakeSize(6, 0);

    [_table addTableColumn:cId];
    [_table addTableColumn:cName];
    [_table addTableColumn:cMaps];
    [_table addTableColumn:cDisp];
    [_table addTableColumn:cValue];
    [_table addTableColumn:cMin];
    [_table addTableColumn:cMax];
    [_table addTableColumn:cKnob];
    [_table addTableColumn:cGuiQ];
    [_table addTableColumn:cPType];
    [_table addTableColumn:cSet];
    _table.dataSource = self;
    _table.delegate = self;
    _table.target = self;
    _table.action = @selector(tableClicked:);
    scroll.documentView = _table;
    [c addSubview:scroll];

    // Tabs (one per map) above the table, with "+" last; Copy/Paste at the right end
    const CGFloat tabAreaW = W - 364 - 160 - 40;                 // room for the tabs; "+" and the Copy/Paste buttons stay visible
    _tabScroll = [[SCTabScrollView alloc] initWithFrame:NSMakeRect(20, H - 176, tabAreaW, 28)];
    _tabScroll.hasVerticalScroller = NO;
    _tabScroll.hasHorizontalScroller = YES;
    _tabScroll.autohidesScrollers = YES;
    _tabScroll.scrollerStyle = NSScrollerStyleOverlay;
    _tabScroll.verticalScrollElasticity = NSScrollElasticityNone;
    _tabScroll.drawsBackground = NO;
    _tabScroll.borderType = NSNoBorder;
    _tabScroll.autoresizingMask = NSViewMinYMargin;
    _tabStrip = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, tabAreaW, 28)];
    _tabScroll.documentView = _tabStrip;
    [c addSubview:_tabScroll];

    _plusBtn = [NSButton buttonWithTitle:@"+" target:self action:@selector(addMap:)];
    _plusBtn.bezelStyle = NSBezelStyleRegularSquare;
    _plusBtn.font = [NSFont systemFontOfSize:15];
    _plusBtn.frame = NSMakeRect(20, H - 175, 34, 26);
    _plusBtn.hidden = YES;
    _plusBtn.autoresizingMask = NSViewMinYMargin;
    [c addSubview:_plusBtn];

    _mapCopyBtn = [NSButton buttonWithTitle:@"Copy map" target:self action:@selector(doCopyMap:)];
    _mapCopyBtn.frame = NSMakeRect(20 + W - 364 - 155, H - 175, 75, 26);
    _mapCopyBtn.enabled = NO;
    _mapCopyBtn.autoresizingMask = NSViewMinYMargin;
    [c addSubview:_mapCopyBtn];

    _mapPasteBtn = [NSButton buttonWithTitle:@"Paste map" target:self action:@selector(doPasteMap:)];
    _mapPasteBtn.frame = NSMakeRect(20 + W - 364 - 78, H - 175, 78, 26);
    _mapPasteBtn.enabled = NO;
    _mapPasteBtn.autoresizingMask = NSViewMinYMargin;
    [c addSubview:_mapPasteBtn];

    _status = [NSTextField labelWithString:@"Open a VST3 plugin or a .json file."];
    _status.lineBreakMode = NSLineBreakByTruncatingTail;
    _status.frame = NSMakeRect(20, 17, W - 40, 18);
    _status.selectable = YES;
    _status.autoresizingMask = NSViewWidthSizable | NSViewMaxYMargin;

    _filterField = [[NSSearchField alloc] initWithFrame:NSMakeRect(320, H - 63, 260, 26)];
    _filterField.placeholderString = @"Filter table (id, name, mapsTo...)";
    _filterField.sendsSearchStringImmediately = YES;
    _filterField.target = self;
    _filterField.delegate = self;
    _filterField.action = @selector(filterChanged:);
    _filterField.autoresizingMask = NSViewMaxXMargin | NSViewMinYMargin;
    [c addSubview:_filterField];
    [c addSubview:_status];

    [self setupHelp:W H:H];
    [self addPluginPanel:c W:W H:H];
    _window.initialFirstResponder = _table;                    // the search field must not start with a blinking cursor
    [_window makeKeyAndOrderFront:nil];
    [_window makeFirstResponder:_table];
    if (_pendingOpenURLs) {                                    // the app was started by a file (Open With / dropped on the icon)
        NSArray<NSURL*>* u = _pendingOpenURLs;
        _pendingOpenURLs = nil;
        dispatch_async(dispatch_get_main_queue(), ^{ [self handleDroppedFiles:u]; });
    }
}

// Finder / Dock: files dropped on the app icon, or "Open With".
- (void)application:(NSApplication*)app openFiles:(NSArray<NSString*>*)files {
    NSMutableArray<NSURL*>* urls = [NSMutableArray array];
    for (NSString* f in files) [urls addObject:[NSURL fileURLWithPath:f]];
    [NSApp replyToOpenOrPrint:NSApplicationDelegateReplySuccess];
    if (!_window) { _pendingOpenURLs = urls; return; }
    dispatch_async(dispatch_get_main_queue(), ^{ [self handleDroppedFiles:urls]; });
}

// One .json file at a time. A folder or several files only get a message for now.
- (void)handleDroppedFiles:(NSArray<NSURL*>*)urls {
    NSString* title = nil;
    NSString* body = nil;
    BOOL isDir = NO;
    if (urls.count != 1) {
        title = @"One file at a time";
        body = @"Drop one .json file at a time.";
    } else {
        [[NSFileManager defaultManager] fileExistsAtPath:urls[0].path isDirectory:&isDir];
        if (isDir && [urls[0].pathExtension caseInsensitiveCompare:@"json"] != NSOrderedSame) {
            title = @"One file at a time";
            body = @"A folder cannot be opened. Drop one .json file at a time.\n\nTo test all the files in a folder, use File > Check Folder of .json Files.";
        } else if ([urls[0].pathExtension caseInsensitiveCompare:@"json"] != NSOrderedSame) {
            title = @"Only .json files";
            body = [NSString stringWithFormat:@"\"%@\" is not a .json file.\n\nOnly .json files can be opened this way. A plugin is opened with the Open plugin button.", urls[0].lastPathComponent];
        }
    }
    if (title) {
        NSAlert* a = [NSAlert new];
        a.alertStyle = NSAlertStyleInformational;
        a.messageText = title;
        a.informativeText = body;
        [a addButtonWithTitle:@"OK"];
        [a runModal];
        return;
    }
    [NSApp activateIgnoringOtherApps:YES];
    [self openJsonAtPath:urls[0].path];
}

// ---------- Help line (between "Open plugin GUI" and the undo buttons) ----------

static NSString* const kHelpDefault = @"Move the mouse over a button, a field or a table column to see what it does. The ? button turns this help off.";

- (void)setHelpText:(NSString*)t {
    if (!_helpLabel) return;
    if (t == nil) t = @"";
    if ([t isEqualToString:_helpLast]) return;
    _helpLast = t;
    _helpLabel.stringValue = t;
    NSRect b = _helpLabel.superview.bounds;
    NSRect f = NSMakeRect(6, 0, MAX(10.0, b.size.width - 12), b.size.height);
    CGFloat h = 0;
    if (t.length > 0) {
        NSRect r = [t boundingRectWithSize:NSMakeSize(f.size.width - 12, 1000)
                                   options:NSStringDrawingUsesLineFragmentOrigin
                                attributes:@{ NSFontAttributeName: _helpLabel.font }];
        h = MIN(ceil(r.size.height), b.size.height);
    }
    f.origin.y = b.size.height - h - 4;                       // the text always starts at the top line
    f.size.height = h;
    _helpLabel.frame = f;
}

- (NSString*)helpForColumnId:(NSString*)ident {
    static NSDictionary* d = nil;
    if (!d) d = @{
        @"id": @"Number of the parameter in this map, counted from 0. Use \"last id\" (top right) to cut the list short.",
        @"name": @"The parameter's name as the plugin reports it. Read only.",
        @"mapsTo": @"Which Console 1 control moves this parameter. The choices depend on the mapType. Each choice can only be used once per map.",
        @"displayName": [NSString stringWithFormat:@"Optional short label for this parameter that Console 1 can show on its display. Console 1 shows at most %lu characters: a longer name is allowed, but the rest is cut off there (you get a reminder, and the cell turns yellow). It does not have to be unique.", (unsigned long)kMaxDisplayNameChars],
        @"value": @"The parameter's value, 0 to 1. Click and type, or drag up and down with the mouse. With the plugin GUI open the two follow each other. Esc cancels what you are typing. A value in orange is different from the plugin's own default value.",
        @"minValue": @"Optional (0 to 1, max 6 decimals). Can be used alone: maxValue then counts as 1.0. The value is placed inside the range, so value 0.5 with minValue 0.6 becomes 0.8 (halfway between 0.6 and 1.0). To flip the direction, fill in both and set minValue above maxValue.",
        @"maxValue": @"Optional (0 to 1, max 6 decimals). Can be used alone: minValue then counts as 0.0. The value is placed inside the range, so value 0.5 with maxValue 0.4 becomes 0.2 (halfway between 0.0 and 0.4). To flip the direction, fill in both and set minValue above maxValue.",
        @"knobMode": @"Optional: how Console 1's knob acts on this parameter (BIPOLAR, REVERSED, SINGLE, SPREAD or SPREAD_REVERSED). Empty = the line is left out.",
        @"guiQuantization": @"Optional whole number from 2 to 15, for stepped parameters (the number of positions). Empty = the line is left out.",
        @"paramType": @"What kind of parameter the plugin says it is (Float, Toggle, Discrete, List ...). Read from the plugin only, never saved. With an opened .json it appears when you open the plugin GUI.",
        @"setValueForDisplay": @"Optional, from 0.0 to 1.0 with one decimal: the value Console 1 sets this parameter to when it builds its display. On compressors, set External S/C to 0.0. If Attack, Release etc. make the display look odd, 0.0 removes them from it too. Choose 0.0 or 1.0 in the list, or \"Enter own value...\" for anything in between. Empty = the line is left out. A wrong value in an opened file is shown in yellow and must be fixed before the file can be saved.",
        @"mCheck": @"Tick the meter that should be used as the map's meter reduction (adds mapsTo). Only one meter per map can be ticked.",
        @"mId": @"Number of the meter in this map.",
        @"mName": @"Name of the meter. Read from the plugin, but it can be edited (Comp and Shape maps only).",
    };
    return ident ? d[ident] : nil;
}

- (void)helpMouseMoved:(NSEvent*)e {
    if (!_helpOn || !_helpLabel) return;
    if (e.window != _window) return;
    NSView* cv = _window.contentView;
    NSPoint pw = e.locationInWindow;
    NSView* hit = [cv hitTest:[cv.superview convertPoint:pw fromView:nil]];
    NSString* text = nil;
    for (NSView* v = hit; v && !text; v = v.superview) {
        if (v == _helpLabel || v == _helpLabel.superview.superview) return;   // over the help box itself: keep the text
        if (v == _table || (_table.headerView && v == _table.headerView)) {
            NSView* tv = (v == _table) ? (NSView*)_table : (NSView*)_table.headerView;
            NSPoint pt = [tv convertPoint:pw fromView:nil];
            NSInteger col = (v == _table) ? [_table columnAtPoint:pt] : [_table.headerView columnAtPoint:pt];
            if (col >= 0 && col < (NSInteger)_table.tableColumns.count)
                text = [self helpForColumnId:_table.tableColumns[(NSUInteger)col].identifier];
            break;
        }
        if (v == _meterTable || (_meterTable.headerView && v == _meterTable.headerView)) {
            NSView* tv = (v == _meterTable) ? (NSView*)_meterTable : (NSView*)_meterTable.headerView;
            NSPoint pt = [tv convertPoint:pw fromView:nil];
            NSInteger col = (v == _meterTable) ? [_meterTable columnAtPoint:pt] : [_meterTable.headerView columnAtPoint:pt];
            if (col >= 0 && col < (NSInteger)_meterTable.tableColumns.count)
                text = [self helpForColumnId:_meterTable.tableColumns[(NSUInteger)col].identifier];
            break;
        }
        if ([v isKindOfClass:[NSButton class]] && v.superview == _tabStrip) {
            text = (((NSButton*)v).action == @selector(closeTab:))
                ? @"Delete this map (you are asked first). At least one map must stay."
                : @"A map. The file can hold several maps, for instance one for each Console 1 section (mapType). Click to show it.";
            break;
        }
        text = [_helpTexts objectForKey:v];
    }
    [self setHelpText:text ? text : kHelpDefault];
}

- (void)addPluginPanel:(NSView*)c W:(CGFloat)W H:(CGFloat)H {
    const CGFloat LEFT = 400;                                    // width of the left panel
    [NSApplication sharedApplication].appearance = [NSAppearance appearanceNamed:NSAppearanceNameDarkAqua];
    _window.backgroundColor = SC_BG;
    {   // a box behind each section: the top bar with the title, the tabs with the table, and the fields on the right
        const CGFloat pX = W - 20 - 300;
        NSRect fr[3] = { NSMakeRect(12, H - 132, W - 24, 124),          // top bar
                         NSMakeRect(12, 44, W - 348, H - 184),           // tabs and table
                         NSMakeRect(pX - 8, 44, 316, H - 184) };        // fields on the right
        for (int i = 0; i < 3; i++) {
            SCBoxView* b = [[SCBoxView alloc] initWithFrame:fr[i]];
            [c addSubview:b positioned:NSWindowBelow relativeTo:nil];
        }
    }
    c.autoresizesSubviews = NO;                                  // move everything that exists to the right, then widen the window
    for (NSView* v in c.subviews) { NSRect f = v.frame; f.origin.x += LEFT - 12; v.frame = f; }
    [_window setContentSize:NSMakeSize(W + LEFT - 16, H)];

    CGFloat PH = c.bounds.size.height;
    NSView* panel = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, LEFT, PH)];
    panel.autoresizingMask = NSViewHeightSizable | NSViewMaxXMargin;
    [c addSubview:panel];

    _plTitle = [NSTextField labelWithString:@"MAPS"];
    _plTitle.font = [NSFont systemFontOfSize:11 weight:NSFontWeightSemibold];
    _plTitle.textColor = [NSColor secondaryLabelColor];
    _plTitle.frame = NSMakeRect(16, PH - 30, LEFT - 32, 16);
    _plTitle.autoresizingMask = NSViewMinYMargin;
    [panel addSubview:_plTitle];

    _plSearch = [[NSSearchField alloc] initWithFrame:NSMakeRect(16, PH - 62, LEFT - 32, 24)];
    _plSearch.target = self; _plSearch.action = @selector(pluginSearchChanged:);
    _plSearch.sendsSearchStringImmediately = YES;
    _plSearch.autoresizingMask = NSViewMinYMargin;
    [panel addSubview:_plSearch];

    _plVendor = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(16, PH - 96, LEFT - 32, 26) pullsDown:NO];
    [_plVendor addItemWithTitle:@"All vendors"];
    _plVendor.target = self; _plVendor.action = @selector(pluginVendorChanged:);
    _plVendor.autoresizingMask = NSViewMinYMargin;
    [panel addSubview:_plVendor];

    NSScrollView* sv = [[NSScrollView alloc] initWithFrame:NSMakeRect(16, 86, LEFT - 32, PH - 86 - 106)];
    sv.hasVerticalScroller = YES;
    sv.borderType = NSNoBorder;
    sv.drawsBackground = NO;
    sv.autoresizingMask = NSViewHeightSizable;
    _plTable = [[SCListTable alloc] initWithFrame:sv.bounds];
    _plTable.focusRingType = NSFocusRingTypeNone;
    _plTable.selectionHighlightStyle = NSTableViewSelectionHighlightStyleNone;
    sv.focusRingType = NSFocusRingTypeNone;
    NSTableColumn* cc = [[NSTableColumn alloc] initWithIdentifier:@"c"];      // a tick = the plugin already has a map
    cc.width = 18; cc.minWidth = 18; cc.maxWidth = 18; cc.resizingMask = NSTableColumnNoResizing;
    [(NSCell*)cc.dataCell setEditable:NO];
    NSTableColumn* cm = [[NSTableColumn alloc] initWithIdentifier:@"m"];
    cm.width = LEFT - 32 - 18 - 20; cm.resizingMask = NSTableColumnAutoresizingMask;
    [(NSCell*)cm.dataCell setEditable:NO];
    [(NSCell*)cm.dataCell setFont:[NSFont systemFontOfSize:12]];
    [(NSCell*)cm.dataCell setLineBreakMode:NSLineBreakByTruncatingTail];
    [_plTable addTableColumn:cc]; [_plTable addTableColumn:cm];
    cc.hidden = YES;                                            // the tick column is only used in the plugin list
    _plTable.headerView = nil;
    _plTable.backgroundColor = SC_PANEL;
    _plTable.rowHeight = 20;
    _plTable.columnAutoresizingStyle = NSTableViewLastColumnOnlyAutoresizingStyle;
    _plTable.allowsExpansionToolTips = YES;
    _plList = [SCPluginList new];
    _plTable.dataSource = _plList; _plTable.delegate = _plList;
    _plTable.target = _plList; _plTable.action = @selector(rowClicked:);
    __weak AppDelegate* ws = self;
    _plList.onPick = ^(NSDictionary* pl) { [ws pickListRow:pl]; };
    sv.documentView = _plTable;
    _plScroll = sv;
    [panel addSubview:sv];

    _plLoadBtn = [NSButton buttonWithTitle:@"Load plugin..." target:self action:@selector(loadPluginToggled:)];
    CGFloat half = (LEFT - 32 - 8) / 2;
    _plLoadBtn.frame = NSMakeRect(16, 10, half, 32);
    _plLoadBtn.autoresizingMask = NSViewMaxYMargin;
    [panel addSubview:_plLoadBtn];
    _plJsonBtn = [NSButton buttonWithTitle:@"Open JSON..." target:self action:@selector(plJsonClicked:)];
    _plJsonBtn.frame = NSMakeRect(16 + half + 8, 10, half, 32);
    _plJsonBtn.autoresizingMask = NSViewMaxYMargin;
    [panel addSubview:_plJsonBtn];
    _plScanBtn = [NSButton buttonWithTitle:@"Scan for plugins" target:self action:@selector(scanInstalled:)];
    _plScanBtn.frame = NSMakeRect(16, 44, LEFT - 32, 32);
    _plScanBtn.autoresizingMask = NSViewMaxYMargin;
    _plScanBtn.hidden = YES;                                    // only in the plugin list
    [panel addSubview:_plScanBtn];
    _plFolderBtn = [NSButton buttonWithTitle:@"Show maps folder" target:self action:@selector(showMapsFolder:)];
    _plFolderBtn.frame = NSMakeRect(16, 44, LEFT - 32, 32);
    _plFolderBtn.autoresizingMask = NSViewMaxYMargin;
    [panel addSubview:_plFolderBtn];

    SCBoxView* lbox = [[SCBoxView alloc] initWithFrame:NSMakeRect(8, 8, LEFT - 16, PH - 16)];     // the box behind the left column
    lbox.autoresizingMask = NSViewHeightSizable;
    [panel addSubview:lbox positioned:NSWindowBelow relativeTo:nil];

    [self updatePluginHelp];
    _openJsonBtn.hidden = YES;                                  // Open JSON... now lives in the left panel
    [self reloadPluginList];
    if (![[NSFileManager defaultManager] fileExistsAtPath:scInstalledFile()])      // the first time: scan
        dispatch_async(dispatch_get_main_queue(), ^{ [self scanInstalled:nil]; });
    _status.textColor = scHex(0xF2A65A);                        // the status line is orange, so it is noticed
    _idLabel.hidden = YES;                                      // the pluginId is only needed in the file
    _openPluginBtn.hidden = YES;                                // plugins are opened from the list (Load plugin...)
    [self scaleLayoutW:W + LEFT - 16 H:H in:c];
}

// Everything is laid out in LW x H and drawn scaled to the window, which keeps its proportions when it is resized.
- (void)scaleLayoutW:(CGFloat)LW H:(CGFloat)H in:(NSView*)c {
    NSView* root = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, LW, H)];
    root.autoresizesSubviews = NO;
    NSArray<NSView*>* subs = [c.subviews copy];
    for (NSView* v in subs) { [v removeFromSuperview]; [root addSubview:v]; }
    c.autoresizesSubviews = NO;
    [c addSubview:root];
    NSSize logical = NSMakeSize(LW, H);
    _window.contentAspectRatio = logical;
    _window.contentMinSize = NSMakeSize(LW * 0.5, H * 0.5);
    void (^fit)(void) = ^{ root.frame = c.bounds; [root setBoundsSize:logical]; root.needsDisplay = YES; };
    [[NSNotificationCenter defaultCenter] addObserverForName:NSWindowDidResizeNotification object:_window queue:nil
                                                  usingBlock:^(NSNotification* note) { fit(); }];
    NSRect vis = [NSScreen mainScreen].visibleFrame;                       // a small screen: start smaller
    CGFloat sc = MIN(1.0, MIN(vis.size.width / LW, (vis.size.height - 40) / H));
    [_window setContentSize:NSMakeSize(LW * sc, H * sc)];
    fit();
    [_window center];
}

- (void)applicationDidBecomeActive:(NSNotification*)n { [self reloadPluginList]; }     // maps may have been added or removed

- (void)reloadPluginList {
    if (!_plList) return;
    NSArray<NSDictionary*>* all = _plMode ? scInstalledPlugins() : scMapList();
    NSDictionary* mi = scMapIndex();
    NSSet* mapIds = mi[@"ids"];
    NSSet* mapNames = mi[@"names"];
    NSMutableSet* vset = [NSMutableSet set];
    for (NSDictionary* pl in all) { NSString* v = pl[@"vendor"]; if (v.length) [vset addObject:v]; }
    NSMutableArray* titles = [NSMutableArray arrayWithObject:@"All vendors"];
    [titles addObjectsFromArray:[[vset allObjects] sortedArrayUsingSelector:@selector(caseInsensitiveCompare:)]];
    NSString* vsel = _plVendor.titleOfSelectedItem ?: @"All vendors";
    if (![titles containsObject:vsel]) vsel = @"All vendors";
    if (![[_plVendor itemTitles] isEqualToArray:titles]) {
        [_plVendor removeAllItems]; [_plVendor addItemsWithTitles:titles];
    }
    [_plVendor selectItemWithTitle:vsel];
    NSString* q = [_plSearch.stringValue lowercaseString];
    NSMutableDictionary* nameCount = [NSMutableDictionary dictionary];          // maps with the same name: show the file name too
    if (!_plMode) for (NSDictionary* pl in all) { NSString* k = [pl[@"name"] lowercaseString]; nameCount[k] = @([nameCount[k] integerValue] + 1); }
    NSMutableArray* items = [NSMutableArray array];
    for (NSDictionary* pl in all) {
        NSString* v = pl[@"vendor"] ?: @"";
        if (![vsel isEqualToString:@"All vendors"] && ![v isEqualToString:vsel]) continue;
        if (q.length) {
            NSString* hay = [[NSString stringWithFormat:@"%@ %@ %@", pl[@"name"] ?: @"", v, pl[@"file"] ?: @""] lowercaseString];
            if ([hay rangeOfString:q].location == NSNotFound) continue;
        }
        NSMutableDictionary* row = [pl mutableCopy];
        if (_plMode) {
            NSString* cid = scNormId(pl[@"cid"] ?: @"");
            BOOL mapped = cid.length && [mapIds containsObject:cid];
            if (!mapped) {                                       // old maps without a pluginId: match on the names
                NSString* stem = [[[pl[@"bundle"] lastPathComponent] stringByDeletingPathExtension] lowercaseString];
                NSString* nm = [(pl[@"name"] ?: @"") lowercaseString];
                mapped = [mapNames containsObject:stem] || [mapNames containsObject:nm];
            }
            row[@"mapped"] = @(mapped);
        } else if ([nameCount[[pl[@"name"] lowercaseString]] integerValue] > 1) {
            row[@"name"] = [NSString stringWithFormat:@"%@  (%@)", pl[@"name"], [pl[@"file"] stringByDeletingPathExtension]];
        }
        [items addObject:row];
    }
    _plList.items = items;
    {
        NSTableColumn* tcc = [_plTable tableColumnWithIdentifier:@"c"];
        NSTableColumn* tcm = [_plTable tableColumnWithIdentifier:@"m"];
        CGFloat avail = _plScroll.contentSize.width - (tcc.hidden ? 0 : tcc.width + 3) - 6;
        tcm.width = MAX(60, avail);
    }
    [_plTable reloadData];
    if (_plMode) {
        _plTitle.stringValue = all.count ? [NSString stringWithFormat:@"INSTALLED PLUGINS (%lu)", (unsigned long)items.count]
                                         : @"INSTALLED PLUGINS - none scanned yet";
        [_plTable deselectAll:nil];
    } else {
        _plTitle.stringValue = all.count ? [NSString stringWithFormat:@"MAPS (%lu)", (unsigned long)items.count] : @"MAPS - none yet";
        NSInteger sel = -1;                                      // the map that is open is highlighted
        for (NSUInteger i = 0; _filePath && i < items.count; i++)
            if ([items[i][@"path"] isEqualToString:_filePath]) { sel = (NSInteger)i; break; }
        if (sel >= 0) {
            [_plTable selectRowIndexes:[NSIndexSet indexSetWithIndex:(NSUInteger)sel] byExtendingSelection:NO];
            [_plTable scrollRowToVisible:sel];
        } else [_plTable deselectAll:nil];
    }
}

// Switches between the list of maps and the list of installed plugins (Load plugin... / Cancel).
- (void)setPluginMode:(BOOL)on {
    _plMode = on;
    _plSearch.stringValue = @"";
    [_plVendor removeAllItems]; [_plVendor addItemWithTitle:@"All vendors"];
    NSString* rememberedVendor = on ? _vendorPlugs : _vendorMaps;
    if (rememberedVendor.length && ![rememberedVendor isEqualToString:@"All vendors"]) {
        [_plVendor addItemWithTitle:rememberedVendor];
        [_plVendor selectItemWithTitle:rememberedVendor];
    }
    [_plTable tableColumnWithIdentifier:@"c"].hidden = !on;
    _plLoadBtn.title = on ? @"Cancel" : @"Load plugin...";
    _plJsonBtn.title = on ? @"Find in Finder..." : @"Open JSON...";
    _plScanBtn.hidden = !on;
    _plFolderBtn.hidden = on;
    CGFloat ph = _plScroll.superview.bounds.size.height, y0 = 86;
    _plScroll.frame = NSMakeRect(16, y0, _plScroll.frame.size.width, ph - y0 - 106);
    [self updatePluginHelp];
    [self reloadPluginList];
    if (on) {
        [self setStatusText:@"Choose a plugin to make its map. Scan for plugins finds new ones."];
        if (![[NSFileManager defaultManager] fileExistsAtPath:scInstalledFile()]) [self scanInstalled:nil];
    }
}
- (void)loadPluginToggled:(id)sender { [self setPluginMode:!_plMode]; _plList.ignoreBefore = [NSProcessInfo processInfo].systemUptime; }
- (void)plJsonClicked:(id)sender {
    if (!_plMode) { [self openJson:nil]; [self reloadPluginList]; return; }
    NSString* before = _pluginPath ?: @"";
    [self openPlugin:nil];
    if (_pluginPath && ![_pluginPath isEqualToString:before]) [self setPluginMode:NO];       // a plugin was opened: back to the maps
}
- (void)pickListRow:(NSDictionary*)row {
    if (_plMode) [self pickInstalledPlugin:row];
    else { [self openJsonAtPath:row[@"path"]]; [self reloadPluginList]; }
    _plList.ignoreBefore = [NSProcessInfo processInfo].systemUptime;
}
- (void)updatePluginHelp {
    if (!_helpTexts) return;
    [_helpTexts setObject:_plMode ? @"Search the installed plugins by name or vendor." : @"Search your maps by name, vendor or file name." forKey:_plSearch];
    [_helpTexts setObject:@"Show only the plugins from one vendor." forKey:_plVendor];
    [_helpTexts setObject:_plMode ? @"The installed VST3 plugins. Click one to open it and read its parameters. A tick means it already has a map."
                                  : @"Your maps (the .json files in the Softube SCMaps folder). Click one to open it. The map that is open is highlighted." forKey:_plTable];
    [_helpTexts setObject:_plMode ? @"Cancel: go back to the list of your maps."
                                  : @"Load plugin: choose a plugin from the list of installed plugins and make a map for it." forKey:_plLoadBtn];
    [_helpTexts setObject:_plMode ? @"Find in Finder: choose a .vst3 file yourself - for a plugin outside the standard VST3 folders."
                                  : @"Open JSON: choose a .json map file yourself, for example one outside the SCMaps folder." forKey:_plJsonBtn];
    [_helpTexts setObject:@"Find the installed VST3 plugins again. Only new or updated plugins are read, so it is quick." forKey:_plScanBtn];
    [_helpTexts setObject:@"Open the SCMaps folder in Finder. There you can copy the maps for your own backup, or delete one. Console 1 reads every .json file in that folder, so do not put other files there." forKey:_plFolderBtn];
}

// About window: our own small window (the standard panel is too small for the licence and trademark notes)
static NSWindow* sAboutWindow = nil;
- (void)showAbout:(id)sender {
    if (sAboutWindow) { [NSApp activateIgnoringOtherApps:YES]; [sAboutWindow makeKeyAndOrderFront:nil]; return; }
    const CGFloat W = 460, pad = 28, tw = W - 2 * pad;
    NSDictionary* info = [NSBundle mainBundle].infoDictionary;
    NSString* ver = [NSString stringWithFormat:@"Version %@ (%@)", info[@"CFBundleShortVersionString"] ?: @"", info[@"CFBundleVersion"] ?: @""];
    NSMutableParagraphStyle* ps = [NSMutableParagraphStyle new];
    ps.alignment = NSTextAlignmentCenter;
    NSString* txt = @"SCmapper makes map files for Softube Console 1 from VST3 plugins. Free software under the MIT License.\n\n"
                    @"SCmapper is not made by or affiliated with Softube. Softube and Console 1 are trademarks of Softube AB.\n\n"
                    @"Uses the Steinberg VST 3 SDK (MIT License, Copyright (c) 2026 Steinberg Media Technologies GmbH).\n"
                    @"VST is a registered trademark of Steinberg Media Technologies GmbH.";
    NSDictionary* at = @{ NSFontAttributeName: [NSFont systemFontOfSize:12], NSForegroundColorAttributeName: [NSColor secondaryLabelColor],
                          NSParagraphStyleAttributeName: ps };
    NSAttributedString* credits = [[NSAttributedString alloc] initWithString:txt attributes:at];
    const CGFloat ch = ceil([credits boundingRectWithSize:NSMakeSize(tw, 10000)
                                                  options:NSStringDrawingUsesLineFragmentOrigin | NSStringDrawingUsesFontLeading].size.height) + 4;
    const CGFloat H = pad + 96 + 10 + 26 + 4 + 18 + 4 + 18 + 16 + ch + pad;
    NSWindow* w = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, W, H)
                                              styleMask:(NSWindowStyleMaskTitled | NSWindowStyleMaskClosable)
                                                backing:NSBackingStoreBuffered defer:NO];
    w.title = @"About SCmapper";
    w.releasedWhenClosed = NO;
    NSView* v = w.contentView;
    CGFloat y = H - pad;
    NSImageView* iv = [NSImageView imageViewWithImage:NSApp.applicationIconImage];
    y -= 96; iv.frame = NSMakeRect((W - 96) / 2, y, 96, 96);
    [v addSubview:iv];
    NSTextField* (^line)(NSString*, NSFont*, NSColor*, CGFloat) = ^NSTextField*(NSString* t, NSFont* f, NSColor* c, CGFloat h) {
        NSTextField* l = [NSTextField labelWithString:t];
        l.font = f; l.textColor = c; l.alignment = NSTextAlignmentCenter;
        return l;
    };
    y -= 10 + 26;
    NSTextField* n = line(@"SCmapper", [NSFont boldSystemFontOfSize:20], [NSColor labelColor], 26);
    n.frame = NSMakeRect(pad, y, tw, 26); [v addSubview:n];
    y -= 4 + 18;
    NSTextField* vl = line(ver, [NSFont systemFontOfSize:12], [NSColor labelColor], 18);
    vl.frame = NSMakeRect(pad, y, tw, 18); [v addSubview:vl];
    y -= 4 + 18;
    NSTextField* cp = line(@"Copyright © 2026 Dan Holm Jensen", [NSFont systemFontOfSize:12], [NSColor labelColor], 18);
    cp.frame = NSMakeRect(pad, y, tw, 18); [v addSubview:cp];
    y -= 16 + ch;
    NSTextField* cr = [NSTextField labelWithAttributedString:credits];
    cr.maximumNumberOfLines = 0;
    cr.lineBreakMode = NSLineBreakByWordWrapping;
    cr.frame = NSMakeRect(pad, y, tw, ch); [v addSubview:cr];
    [w center];
    sAboutWindow = w;
    [NSApp activateIgnoringOtherApps:YES];
    [w makeKeyAndOrderFront:nil];
}

// Opens the SCMaps folder in Finder (made if it does not exist yet)
- (void)showMapsFolder:(id)sender {
    NSString* dir = scMapsFolder();
    if (!dir) { [self setStatusText:@"The SCMaps folder could not be opened."]; return; }
    [[NSWorkspace sharedWorkspace] openURL:[NSURL fileURLWithPath:dir isDirectory:YES]];
    [self setStatusText:@"The maps folder is open in Finder."];
}

- (void)pluginSearchChanged:(id)sender { [self reloadPluginList]; }
- (void)pluginVendorChanged:(id)sender {
    NSString* t = _plVendor.titleOfSelectedItem;
    if (_plMode) _vendorPlugs = t; else _vendorMaps = t;
    [self reloadPluginList];
}

- (void)pickInstalledPlugin:(NSDictionary*)pl {
    NSString* b = pl[@"bundle"];
    if (!b.length || ![[NSFileManager defaultManager] fileExistsAtPath:b]) {
        [self setStatusText:@"That plugin is no longer installed. Click Scan for plugins to update the list."];
        return;
    }
    [self openPluginAtPath:b className:pl[@"name"]];
    if ([_pluginPath isEqualToString:b]) [self setPluginMode:NO];
}

- (void)scanInstalled:(id)sender {
    if (_scanning) return;
    _scanning = YES;
    _plScanBtn.enabled = NO;
    [self setStatusText:@"Scanning for plugins..."];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSInteger nb = 0;
        NSInteger n = scScanInstalled(^(NSInteger i, NSInteger tot, NSString* name) {
            dispatch_async(dispatch_get_main_queue(), ^{
                [self setStatusText:[NSString stringWithFormat:@"Scanning for plugins... %ld / %ld  %@", (long)(i + 1), (long)tot, name]];
            });
        }, &nb);
        dispatch_async(dispatch_get_main_queue(), ^{
            self->_scanning = NO;
            self->_plScanBtn.enabled = YES;
            [self reloadPluginList];
            [self setStatusText:[NSString stringWithFormat:@"%ld plugins found in %ld files.", (long)n, (long)nb]];
        });
    });
}

- (void)checkFolder:(id)sender {
    [_window makeFirstResponder:nil];
    NSOpenPanel* op = [NSOpenPanel openPanel];
    op.canChooseFiles = NO;
    op.canChooseDirectories = YES;
    op.allowsMultipleSelection = NO;
    op.prompt = @"Check";
    op.message = @"Choose a folder with .json files (sub folders are included)";
    NSString* start = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Application Support/Softube/SCMaps"];
    if ([[NSFileManager defaultManager] fileExistsAtPath:start]) op.directoryURL = [NSURL fileURLWithPath:start];
    if ([op runModal] != NSModalResponseOK || !op.URL) return;
    [self checkFolderAtPath:op.URL.path];
}

// File > Check One .json File...: the same test as for a folder, but for one file.
- (void)checkFile:(id)sender {
    [_window makeFirstResponder:nil];
    NSOpenPanel* op = [NSOpenPanel openPanel];
    op.canChooseFiles = YES;
    op.canChooseDirectories = NO;
    op.allowsMultipleSelection = NO;
    op.allowedFileTypes = @[@"json"];
    op.prompt = @"Check";
    op.message = @"Choose the .json file to check";
    NSString* start = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Application Support/Softube/SCMaps"];
    if ([[NSFileManager defaultManager] fileExistsAtPath:start]) op.directoryURL = [NSURL fileURLWithPath:start];
    if ([op runModal] != NSModalResponseOK || !op.URL) return;
    [self checkFolderAtPath:op.URL.path.stringByDeletingLastPathComponent onlyFile:op.URL.path.lastPathComponent];
}

- (void)checkFolderAtPath:(NSString*)dir { [self checkFolderAtPath:dir onlyFile:nil]; }

- (void)checkFolderAtPath:(NSString*)dir onlyFile:(NSString*)only {
    [self setStatusText:@"Checking the .json files ..."];
    NSMutableArray<NSString*>* files = [NSMutableArray array];
    for (NSString* rel in (id<NSFastEnumeration>)(only ? (id)@[only] : (id)[[NSFileManager defaultManager] enumeratorAtPath:dir])) {
        if ([rel.pathExtension caseInsensitiveCompare:@"json"] != NSOrderedSame) continue;
        if ([rel hasPrefix:@"."] || [rel containsString:@"/."]) continue;            // hidden files
        [files addObject:rel];
    }
    [files sortUsingSelector:@selector(localizedStandardCompare:)];
    if (files.count == 0) {
        NSAlert* a = [NSAlert new];
        a.messageText = @"No .json files found";
        a.informativeText = dir;
        [a addButtonWithTitle:@"OK"];
        [a runModal];
        [self setStatusText:@"No .json files found in that folder."];
        return;
    }
    NSMutableString* bad = [NSMutableString string];
    NSMutableArray<NSString*>* okList = [NSMutableArray array];
    NSUInteger nBad = 0;
    NSMutableArray<NSString*>* badFiles = [NSMutableArray array];
    NSMutableArray<NSString*>* commaFiles = [NSMutableArray array];
    NSUInteger commaTotal = 0;
    for (NSString* rel in files) {
        {
            NSString* rawText = [NSString stringWithContentsOfFile:[dir stringByAppendingPathComponent:rel] encoding:NSUTF8StringEncoding error:nil];
            NSUInteger nComma = 0;
            if (rawText) removeTrailingCommas(rawText, &nComma);
            if (nComma) { [commaFiles addObject:rel]; commaTotal += nComma; }
        }
        std::vector<std::string> pr = checkJsonFile([dir stringByAppendingPathComponent:rel]);
        if (pr.empty()) { [okList addObject:rel]; continue; }
        ++nBad;
        [badFiles addObject:rel];
        [bad appendFormat:@"%@\n", rel];
        for (const std::string& line : pr) {
            NSString* ln = [NSString stringWithUTF8String:line.c_str()];
            [bad appendFormat:@"   - %@\n", ln ? ln : @"(a text that could not be shown)"];
        }
        [bad appendString:@"\n"];
    }
    NSMutableString* report = [NSMutableString stringWithFormat:
        @"%@: %@\n%lu .json file%@ checked: %lu without problems, %lu with problems.\n\n",
        only ? @"File" : @"Folder", only ? [dir stringByAppendingPathComponent:only] : dir,
        (unsigned long)files.count, files.count == 1 ? @"" : @"s", (unsigned long)okList.count, (unsigned long)nBad];
    if (commaFiles.count)
        [report appendFormat:@"%lu extra comma(s) right before } or ] in %lu file(s) - the button \"Fix commas...\" removes them.\n\n",
         (unsigned long)commaTotal, (unsigned long)commaFiles.count];
    if (nBad > 0) [report appendFormat:@"FILES WITH PROBLEMS\n\n%@", bad];
    if (okList.count > 0) [report appendFormat:@"WITHOUT PROBLEMS\n%@\n", [okList componentsJoinedByString:@"\n"]];
    [report appendString:@"\nNothing has been changed in any file."];

    NSScrollView* sv = [[NSScrollView alloc] initWithFrame:NSMakeRect(0, 0, 680, 380)];
    sv.hasVerticalScroller = YES;
    sv.borderType = NSBezelBorder;
    NSTextView* tv = [[NSTextView alloc] initWithFrame:NSMakeRect(0, 0, 680, 380)];
    tv.editable = NO;
    tv.selectable = YES;
    tv.font = [NSFont monospacedSystemFontOfSize:11 weight:NSFontWeightRegular];
    tv.minSize = NSMakeSize(0, 380);
    tv.maxSize = NSMakeSize(CGFLOAT_MAX, CGFLOAT_MAX);
    tv.verticallyResizable = YES;
    tv.horizontallyResizable = NO;
    tv.autoresizingMask = NSViewWidthSizable;
    tv.textContainer.widthTracksTextView = YES;
    tv.string = report;
    sv.documentView = tv;

    NSAlert* res = [NSAlert new];
    res.alertStyle = nBad ? NSAlertStyleWarning : NSAlertStyleInformational;
    res.messageText = nBad ? @"Some .json files have problems" : @"No problems found";
    res.informativeText = @"";
    res.accessoryView = sv;
    NSInteger iFix = -1, iCommas = -1, iCopy = 1;
    if (nBad) {
        NSInteger nb = 0;
        [res addButtonWithTitle:@"Fix problems..."]; iFix = nb++;
        if (commaFiles.count) { [res addButtonWithTitle:@"Fix commas..."]; iCommas = nb++; }
        [res addButtonWithTitle:@"Copy list"]; iCopy = nb++;
        [res addButtonWithTitle:@"Close"];
    } else {
        [res addButtonWithTitle:@"Close"];
        [res addButtonWithTitle:@"Copy list"];
    }
    [self setStatusText:[NSString stringWithFormat:@"Checked %lu .json files: %lu with problems.", (unsigned long)files.count, (unsigned long)nBad]];
    NSInteger pick = (NSInteger)[res runModal] - (NSInteger)NSAlertFirstButtonReturn;
    if (pick == iFix) {
        [self fixProblemFiles:badFiles inDir:dir];
    } else if (pick == iCommas) {
        [self fixCommasInFiles:commaFiles inDir:dir];
        [self checkFolderAtPath:dir onlyFile:only];          // back to the test, so the other problems can be fixed
    } else if (pick == iCopy) {
        [[NSPasteboard generalPasteboard] clearContents];
        [[NSPasteboard generalPasteboard] setString:report forType:NSPasteboardTypeString];
        [self setStatusText:@"The list was copied."];
    }
}

// Folder check: one editor window per problem. "Save and check again" saves the file (the original goes to a backup folder first),
// checks it again and shows the next problem; when the file is clean the next file comes.
// "Skip this problem" can be undone with "Back to last skipped" (also into the file before).
- (void)fixButton:(NSButton*)sender {
    if (sender.tag == 6) { if (_fixCompleteBlock) _fixCompleteBlock(); return; }        // "Complete from plugin...": the editor stays open
    [NSApp stopModalWithCode:sender.tag];
}

// File > Manage Check Backups...: the originals saved by "Fix problems" / "Fix commas" can be looked at or removed here.
- (void)manageBackups:(id)sender {
    NSFileManager* fm = [NSFileManager defaultManager];
    NSString* root = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Application Support/SCmapper/CheckBackups"];
    NSArray<NSString*>* runs = [[fm contentsOfDirectoryAtPath:root error:nil] sortedArrayUsingSelector:@selector(compare:)];
    NSDateFormatter* parse = [NSDateFormatter new];
    parse.dateFormat = @"yyyyMMdd-HHmmss";
    NSDateFormatter* show = [NSDateFormatter new];
    show.dateStyle = NSDateFormatterMediumStyle;
    show.timeStyle = NSDateFormatterShortStyle;
    NSMutableArray<NSString*>* lines = [NSMutableArray array];
    NSUInteger totalFiles = 0;
    unsigned long long totalBytes = 0;
    for (NSString* run in runs) {
        if ([run hasPrefix:@"."]) continue;
        NSString* rp = [root stringByAppendingPathComponent:run];
        NSUInteger nf = 0;
        for (NSString* rel in [fm enumeratorAtPath:rp]) {
            NSDictionary* at = [fm attributesOfItemAtPath:[rp stringByAppendingPathComponent:rel] error:nil];
            if ([at.fileType isEqualToString:NSFileTypeRegular]) { ++nf; totalBytes += at.fileSize; }
        }
        if (nf == 0) continue;
        NSDate* dt = [parse dateFromString:run];
        [lines addObject:[NSString stringWithFormat:@"%@   -   %lu file%@", dt ? [show stringFromDate:dt] : run, (unsigned long)nf, nf == 1 ? @"" : @"s"]];
        totalFiles += nf;
    }
    NSAlert* a = [NSAlert new];
    if (totalFiles == 0) {
        a.messageText = @"No backups";
        a.informativeText = @"When you fix files from Check Folder (Fix problems or Fix commas), the originals are saved first in\n~/Library/Application Support/SCmapper/CheckBackups.\n\nThere is nothing there now.";
        [a addButtonWithTitle:@"OK"];
        [a runModal];
        return;
    }
    NSMutableString* list = [NSMutableString string];
    const NSUInteger shownLines = MIN(lines.count, (NSUInteger)12);
    for (NSUInteger i = lines.count - shownLines; i < lines.count; ++i) [list appendFormat:@"%@\n", lines[i]];
    if (lines.count > shownLines) [list insertString:[NSString stringWithFormat:@"(%lu older fix runs not listed)\n", (unsigned long)(lines.count - shownLines)] atIndex:0];
    a.alertStyle = NSAlertStyleInformational;
    a.messageText = @"Backups of fixed files";
    a.informativeText = [NSString stringWithFormat:
        @"%lu backup file%@ (%@) from %lu fix run%@. They are copies of the files as they were before you fixed them. "
        @"Delete them when you have tested that the fixed files work.\n\n%@",
        (unsigned long)totalFiles, totalFiles == 1 ? @"" : @"s",
        [NSByteCountFormatter stringFromByteCount:(long long)totalBytes countStyle:NSByteCountFormatterCountStyleFile],
        (unsigned long)lines.count, lines.count == 1 ? @"" : @"s", list];
    [a addButtonWithTitle:@"Show in Finder"];
    [a addButtonWithTitle:@"Delete all backups..."];
    [a addButtonWithTitle:@"Close"];
    NSModalResponse r = [a runModal];
    if (r == NSAlertFirstButtonReturn) {
        [[NSWorkspace sharedWorkspace] openURL:[NSURL fileURLWithPath:root]];
    } else if (r == NSAlertSecondButtonReturn) {
        NSAlert* c = [NSAlert new];
        c.alertStyle = NSAlertStyleWarning;
        c.messageText = [NSString stringWithFormat:@"Delete all %lu backup file%@?", (unsigned long)totalFiles, totalFiles == 1 ? @"" : @"s"];
        c.informativeText = @"They are moved to the Trash. After that, the files from before the fixes are only in the Trash (until you empty it).";
        [c addButtonWithTitle:@"Move to Trash"];
        [c addButtonWithTitle:@"Cancel"];
        if ([c runModal] != NSAlertFirstButtonReturn) { [self setStatusText:@"The backups were kept."]; return; }
        NSError* terr = nil;
        BOOL ok = [fm trashItemAtURL:[NSURL fileURLWithPath:root] resultingItemURL:nil error:&terr];
        if (!ok) ok = [fm removeItemAtPath:root error:&terr];
        [self setStatusText:ok ? @"The backups were moved to the Trash."
                               : [NSString stringWithFormat:@"The backups could not be deleted (%@).", terr.localizedDescription]];
    }
}

// Folder check: removes the commas that stand right before } or ] in the given files (the originals are saved first).
- (void)fixCommasInFiles:(NSArray<NSString*>*)rels inDir:(NSString*)dir {
    NSUInteger total = 0;
    for (NSString* rel in rels) {
        NSString* t = [NSString stringWithContentsOfFile:[dir stringByAppendingPathComponent:rel] encoding:NSUTF8StringEncoding error:nil];
        NSUInteger n = 0;
        if (t) removeTrailingCommas(t, &n);
        total += n;
    }
    if (total == 0) { [self setStatusText:@"No extra commas found."]; return; }

    NSAlert* ask = [NSAlert new];
    ask.alertStyle = NSAlertStyleWarning;
    ask.messageText = [NSString stringWithFormat:@"Remove %lu extra comma%@ in %lu file%@?",
                       (unsigned long)total, total == 1 ? @"" : @"s", (unsigned long)rels.count, rels.count == 1 ? @"" : @"s"];
    ask.informativeText = @"Only commas that stand right before a closing } or ] are removed. Nothing else in the files is changed.\n\n"
                          @"The originals are saved first in ~/Library/Application Support/SCmapper/CheckBackups.";
    [ask addButtonWithTitle:@"Remove commas"];
    [ask addButtonWithTitle:@"Cancel"];
    if ([ask runModal] != NSAlertFirstButtonReturn) { [self setStatusText:@"Cancelled - nothing was changed."]; return; }

    NSFileManager* fm = [NSFileManager defaultManager];
    NSDateFormatter* df = [NSDateFormatter new];
    df.dateFormat = @"yyyyMMdd-HHmmss";
    NSString* backupRoot = [[NSHomeDirectory() stringByAppendingPathComponent:@"Library/Application Support/SCmapper/CheckBackups"]
                            stringByAppendingPathComponent:[df stringFromDate:[NSDate date]]];
    NSUInteger removedTotal = 0, fixedFiles = 0;
    NSMutableArray<NSString*>* failed = [NSMutableArray array];
    NSMutableArray<NSString*>* stillBad = [NSMutableArray array];
    for (NSString* rel in rels) {
        NSString* path = [dir stringByAppendingPathComponent:rel];
        NSString* t = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:nil];
        if (!t) { [failed addObject:rel]; continue; }
        NSUInteger n = 0;
        NSString* nt = removeTrailingCommas(t, &n);
        if (n == 0) continue;
        NSString* bp = [backupRoot stringByAppendingPathComponent:rel];
        [fm createDirectoryAtPath:[bp stringByDeletingLastPathComponent] withIntermediateDirectories:YES attributes:nil error:nil];
        [fm removeItemAtPath:bp error:nil];
        [fm copyItemAtPath:path toPath:bp error:nil];
        NSError* werr = nil;
        if (![nt writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:&werr]) { [failed addObject:rel]; continue; }
        removedTotal += n;
        ++fixedFiles;
        if (!checkJsonFile(path).empty()) [stillBad addObject:rel];
    }

    NSMutableString* msg = [NSMutableString stringWithFormat:@"Removed %lu extra comma%@ in %lu file%@.\n\nThe originals are saved in ~/Library/Application Support/SCmapper/CheckBackups. When you have tested the files, File > Manage Check Backups... removes them.",
                            (unsigned long)removedTotal, removedTotal == 1 ? @"" : @"s", (unsigned long)fixedFiles, fixedFiles == 1 ? @"" : @"s"];
    if (stillBad.count) {
        [msg appendFormat:@"\n\n%lu of these files still have other problems (the check is shown again next - use Fix problems... there):\n", (unsigned long)stillBad.count];
        for (NSUInteger i = 0; i < stillBad.count && i < 15; ++i) [msg appendFormat:@"%@\n", stillBad[i]];
        if (stillBad.count > 15) [msg appendString:@"..."];
    }
    if (failed.count) [msg appendFormat:@"\n\n%lu file%@ could not be changed.", (unsigned long)failed.count, failed.count == 1 ? @"" : @"s"];
    NSAlert* done = [NSAlert new];
    done.messageText = @"Commas fixed";
    done.informativeText = msg;
    [done addButtonWithTitle:@"OK"];
    [done runModal];
    [self setStatusText:[NSString stringWithFormat:@"Removed %lu extra comma%@ in %lu file%@.",
                         (unsigned long)removedTotal, removedTotal == 1 ? @"" : @"s", (unsigned long)fixedFiles, fixedFiles == 1 ? @"" : @"s"]];
}

// Fix editor, "Complete from plugin...": fills in the missing fields (id, paramId, name, value) of EVERY incomplete parameter in the text of the
// editor (all maps), from the plugin's own parameter list. What will be filled in is shown first. Returns the new text, or nil when nothing
// was changed (cancelled, nothing to do). *summary = a short text for the editor.
- (NSString*)completeAllInText:(NSString*)text noParamIdOk:(BOOL)noParamIdOk summary:(NSString**)summary {
    void (^warn)(NSString*, NSString*) = ^(NSString* title, NSString* body) {
        NSAlert* wa = [NSAlert new];
        wa.alertStyle = NSAlertStyleWarning;
        wa.messageText = title;
        wa.informativeText = body;
        [wa addButtonWithTitle:@"OK"];
        [wa runModal];
    };
    NSDictionary* root = [NSJSONSerialization JSONObjectWithData:[text dataUsingEncoding:NSUTF8StringEncoding] options:0 error:nil];
    NSArray* maps = [root isKindOfClass:[NSDictionary class]] ? root[@"maps"] : nil;
    const NSUInteger n = text.length;
    NSRange mk = rxFind(text, @"\"maps\"\\s*:\\s*\\[", NSMakeRange(0, n));
    if (![maps isKindOfClass:[NSArray class]] || maps.count == 0 || mk.location == NSNotFound) {
        warn(@"The text is not valid JSON", @"The maps cannot be read, so it is not possible to tell what is missing. Fix the text first (for instance a missing bracket), then try again.");
        return nil;
    }

    // writes the fields into the text of one parameter object (every key where the main program writes it: id, paramId, name, mapsTo, value)
    NSString* (^applyFields)(NSString*, NSDictionary*, NSArray<NSArray<NSString*>*>*) =
    ^NSString*(NSString* objIn, NSDictionary* pd, NSArray<NSArray<NSString*>*>* fields) {
        NSMutableString* obj = [objIn mutableCopy];
        NSMutableArray<NSArray<NSString*>*>* inserts = [NSMutableArray array];
        for (NSArray<NSString*>* f in fields) {
            if (pd[f[0]] == nil) { [inserts addObject:f]; continue; }
            // the key is there but has the wrong type (for instance a number written as text): replace its value
            NSString* pat = [NSString stringWithFormat:@"(\"%@\"\\s*:\\s*)(\"(?:\\\\.|[^\"\\\\])*\"|[^,}\\s]+)", f[0]];
            NSRegularExpression* re = [NSRegularExpression regularExpressionWithPattern:pat options:0 error:nil];
            NSTextCheckingResult* m = [re firstMatchInString:obj options:0 range:NSMakeRange(0, obj.length)];
            if (m && m.numberOfRanges > 2) [obj replaceCharactersInRange:[m rangeAtIndex:2] withString:f[1]];
        }
        if (inserts.count) {
            NSUInteger k = 1;
            while (k < obj.length) { unichar c = [obj characterAtIndex:k]; if (c == ' ' || c == '\t' || c == '\n' || c == '\r') ++k; else break; }
            NSString* sep = [obj substringWithRange:NSMakeRange(1, k - 1)];
            const BOOL emptyObj = (k < obj.length && [obj characterAtIndex:k] == '}');
            NSArray<NSString*>* order = @[@"id", @"paramId", @"name", @"mapsTo", @"value"];
            for (NSArray<NSString*>* f in inserts) {
                NSUInteger ki = [order indexOfObject:f[0]];
                BOOL done = NO;
                for (NSInteger q = (NSInteger)ki - 1; q >= 0 && !done; --q) {
                    NSString* pat = [NSString stringWithFormat:@"\"%@\"\\s*:\\s*(\"(?:\\\\.|[^\"\\\\])*\"|[^,}\\s]+)", order[(NSUInteger)q]];
                    NSRegularExpression* re = [NSRegularExpression regularExpressionWithPattern:pat options:0 error:nil];
                    NSTextCheckingResult* m = [re firstMatchInString:obj options:0 range:NSMakeRange(0, obj.length)];
                    if (!m) continue;
                    [obj insertString:[NSString stringWithFormat:@",%@\"%@\": %@", sep, f[0], f[1]] atIndex:NSMaxRange(m.range)];
                    done = YES;
                }
                if (!done) {
                    const BOOL emptyNow = emptyObj && obj.length == 2 + sep.length;
                    [obj insertString:[NSString stringWithFormat:@"%@\"%@\": %@%@", sep, f[0], f[1], emptyNow ? @"" : @","] atIndex:1];
                }
            }
        }
        return obj;
    };

    struct PluginLookup {
        bool tried = false, ok = false;
        std::string why;
        Entry pe;
        std::map<unsigned long long, const Param*> byPid;
        std::map<long long, const Param*> byId;
        std::map<std::string, std::vector<const Param*>> byName;
    };
    std::map<std::string, PluginLookup> plugins;

    NSMutableArray<NSDictionary*>* plans = [NSMutableArray array];      // one per parameter that can be completed
    NSMutableString* okText = [NSMutableString string];
    NSMutableString* badText = [NSMutableString string];
    size_t nFields = 0, nUnresolved = 0, nIncomplete = 0;
    NSString* pluginShown = nil;

    for (NSUInteger mi = 0; mi < maps.count; ++mi) {
        NSDictionary* md = maps[mi];
        if (![md isKindOfClass:[NSDictionary class]]) continue;
        NSArray* params = md[@"parameters"];
        if (![params isKindOfClass:[NSArray class]]) continue;
        NSString* mapName = [md[@"mapName"] isKindOfClass:[NSString class]] ? md[@"mapName"] : [NSString stringWithFormat:@"%lu", (unsigned long)(mi + 1)];
        NSString* mapPrefix = maps.count > 1 ? [NSString stringWithFormat:@"Map \"%@\": ", mapName] : @"";
        NSString* pidS = [md[@"pluginId"] isKindOfClass:[NSString class]] ? md[@"pluginId"] : @"";
        NSString* pnS = [md[@"pluginName"] isKindOfClass:[NSString class]] ? md[@"pluginName"] : @"";
        const std::string pid(pidS.UTF8String ?: ""), pn(pnS.UTF8String ?: "");
        NSRange mo = jsonNthObject(text, NSMaxRange(mk), n, mi);
        NSRange pk = mo.location != NSNotFound ? rxFind(text, @"\"parameters\"\\s*:\\s*\\[", mo) : NSMakeRange(NSNotFound, 0);

        for (NSUInteger pj = 0; pj < params.count; ++pj) {
            NSDictionary* pd = params[pj];
            if (![pd isKindOfClass:[NSDictionary class]]) continue;
            Param p;
            p.id = -1; p.paramId = 0; p.value = 0;
            id v;
            v = pd[@"id"];      p.missId      = ![v isKindOfClass:[NSNumber class]]; if (!p.missId)      p.id = [v longLongValue];
            v = pd[@"paramId"]; p.missParamId = ![v isKindOfClass:[NSNumber class]]; if (!p.missParamId) p.paramId = [v unsignedLongLongValue];
            v = pd[@"name"];    p.missName    = ![v isKindOfClass:[NSString class]]; if (!p.missName)    p.name = std::string([v UTF8String] ?: "");
            v = pd[@"value"];   p.missValue   = ![v isKindOfClass:[NSNumber class]]; if (!p.missValue)   p.value = [v doubleValue];
            if (missingFieldsText(p, noParamIdOk).empty()) continue;
            ++nIncomplete;
            NSString* label;
            if (!p.missName) label = [NSString stringWithFormat:@"%@\"%s\"", mapPrefix, p.name.c_str()];
            else if (!p.missId) label = [NSString stringWithFormat:@"%@id %lld", mapPrefix, p.id];
            else label = [NSString stringWithFormat:@"%@parameter number %lu", mapPrefix, (unsigned long)(pj + 1)];

            NSString* whyNot = nil;
            const Param* cand = nullptr;
            std::string how, why;
            NSRange po = pk.location != NSNotFound ? jsonNthObject(text, NSMaxRange(pk), NSMaxRange(mo), pj) : NSMakeRange(NSNotFound, 0);
            if (po.location == NSNotFound) {
                whyNot = @"its place in the text could not be found";
            } else if (pid.empty() || pn.empty()) {
                whyNot = @"the map has no pluginName or pluginId";
            } else {
                PluginLookup& pl = plugins[pid];
                if (!pl.tried) {
                    pl.tried = true;
                    [self setStatusText:@"Looking for the plugin in the VST3 folders ..."];
                    int idx = -1;
                    NSString* found = findPluginByName(pn, pid, idx);
                    if (!found) {
                        NSAlert* la = [NSAlert new];
                        la.alertStyle = NSAlertStyleWarning;
                        la.messageText = @"Plugin not found";
                        la.informativeText = [NSString stringWithFormat:@"The plugin \"%@\" was not found in the VST3 folders (/Library/Audio/Plug-Ins/VST3 and ~/Library/Audio/Plug-Ins/VST3).\n\nYou can look for it yourself.", pnS];
                        [la addButtonWithTitle:@"Locate..."];
                        [la addButtonWithTitle:@"Skip"];
                        if ([la runModal] == NSAlertFirstButtonReturn) {
                            NSString* chosen = [self chooseFileWithPrompt:@"Locate the plugin" location:@"/Library/Audio/Plug-Ins/VST3" extension:@"vst3"];
                            if (chosen) {
                                const int i = findAudioClassIndex(chosen, pid);
                                if (i >= 0) { found = chosen; idx = i; }
                                else pl.why = "the file that was chosen is not this plugin (the pluginId does not match)";
                            }
                        }
                    }
                    if (!found) {
                        if (pl.why.empty()) pl.why = "the plugin \"" + pn + "\" was not found";
                    } else {
                        std::string err;
                        if (!loadPlugin(found, idx, pl.pe, err)) pl.why = "the plugin could not be read: " + err;
                        else {
                            pl.ok = true;
                            for (const Param& pp : pl.pe.params) { pl.byPid[pp.paramId] = &pp; pl.byId[pp.id] = &pp; pl.byName[pp.name].push_back(&pp); }
                            if (!pluginShown) pluginShown = pnS;
                        }
                    }
                }
                if (!pl.ok) whyNot = [NSString stringWithUTF8String:pl.why.c_str()];
                else {
                    cand = matchPluginParam(p, pl.byPid, pl.byId, pl.byName, how, why);
                    if (!cand) whyNot = [NSString stringWithUTF8String:why.c_str()];
                }
            }
            if (!cand) {
                ++nUnresolved;
                [badText appendFormat:@"%@: %@\n", label, whyNot ?: @"cannot be decided"];
                continue;
            }
            NSMutableArray<NSArray<NSString*>*>* fields = [NSMutableArray array];       // {key, JSON value text}
            NSMutableArray<NSString*>* parts = [NSMutableArray array];
            if (p.missId) { [fields addObject:@[@"id", [NSString stringWithFormat:@"%lld", cand->id]]]; [parts addObject:[NSString stringWithFormat:@"id %lld", cand->id]]; }
            if (p.missParamId && !noParamIdOk) { [fields addObject:@[@"paramId", [NSString stringWithFormat:@"%llu", cand->paramId]]]; [parts addObject:[NSString stringWithFormat:@"paramId %llu", cand->paramId]]; }
            if (p.missName) { [fields addObject:@[@"name", [NSString stringWithFormat:@"\"%s\"", esc(cand->name).c_str()]]]; [parts addObject:[NSString stringWithFormat:@"name \"%s\"", cand->name.c_str()]]; }
            if (p.missValue) {
                NSString* vt = [NSString stringWithUTF8String:num(cand->value).c_str()];
                [fields addObject:@[@"value", vt]];
                [parts addObject:[NSString stringWithFormat:@"value %@ (the plugin's default)", vt]];
            }
            if (fields.count == 0) continue;
            nFields += fields.count;
            [plans addObject:@{ @"loc": @(po.location), @"len": @(po.length), @"pd": pd, @"fields": fields }];
            [okText appendFormat:@"%@:  %@     [found by %s]\n", label, [parts componentsJoinedByString:@", "], how.c_str()];
        }
    }
    if (nIncomplete == 0) { warn(@"Nothing is missing", @"Every parameter in the text already has id, paramId, name and value."); return nil; }

    NSMutableString* report = [NSMutableString string];
    if (okText.length) [report appendFormat:@"WILL BE FILLED IN (%zu field%s in %lu parameter%s)\n\n%@\n", nFields, nFields == 1 ? "" : "s",
                         (unsigned long)plans.count, plans.count == 1 ? "" : "s", okText];
    if (badText.length) [report appendFormat:@"CANNOT BE DECIDED (%zu parameter%s) - they stay as they are\n\n%@\n", nUnresolved, nUnresolved == 1 ? "" : "s", badText];
    NSScrollView* sv = [[NSScrollView alloc] initWithFrame:NSMakeRect(0, 0, 640, 300)];
    sv.hasVerticalScroller = YES;
    sv.borderType = NSBezelBorder;
    NSTextView* rtv = [[NSTextView alloc] initWithFrame:NSMakeRect(0, 0, 640, 300)];
    rtv.editable = NO;
    rtv.selectable = YES;
    rtv.font = [NSFont monospacedSystemFontOfSize:11 weight:NSFontWeightRegular];
    rtv.minSize = NSMakeSize(0, 300);
    rtv.maxSize = NSMakeSize(CGFLOAT_MAX, CGFLOAT_MAX);
    rtv.verticallyResizable = YES;
    rtv.horizontallyResizable = NO;
    rtv.autoresizingMask = NSViewWidthSizable;
    rtv.textContainer.widthTracksTextView = YES;
    rtv.string = report;
    sv.documentView = rtv;
    NSAlert* a = [NSAlert new];
    a.alertStyle = plans.count ? NSAlertStyleInformational : NSAlertStyleWarning;
    a.messageText = @"Complete from plugin";
    a.informativeText = [NSString stringWithFormat:@"%@A value that is filled in is the plugin's own default value - please check it. The text in the editor is changed, but nothing is saved until you press Save.",
                         pluginShown ? [NSString stringWithFormat:@"Plugin: %@\n", pluginShown] : @""];
    a.accessoryView = sv;
    if (plans.count == 0) {
        [a addButtonWithTitle:@"OK"];
        [a runModal];
        return nil;
    }
    [a addButtonWithTitle:@"Apply"];
    [a addButtonWithTitle:@"Cancel"];
    if ([a runModal] != NSAlertFirstButtonReturn) return nil;

    // from the last parameter to the first, so the places of the earlier ones stay right
    NSArray* sorted = [plans sortedArrayUsingComparator:^NSComparisonResult(NSDictionary* x, NSDictionary* y) {
        return [y[@"loc"] compare:x[@"loc"]];
    }];
    NSMutableString* out = [text mutableCopy];
    for (NSDictionary* pl in sorted) {
        const NSRange r = NSMakeRange([pl[@"loc"] unsignedIntegerValue], [pl[@"len"] unsignedIntegerValue]);
        NSString* newObj = applyFields([out substringWithRange:r], pl[@"pd"], pl[@"fields"]);
        [out replaceCharactersInRange:r withString:newObj];
    }
    if (summary)
        *summary = [NSString stringWithFormat:@"Filled in %zu field%s in %lu parameter%s from the plugin (not saved yet). Check them, then save.%@",
                    nFields, nFields == 1 ? "" : "s", (unsigned long)plans.count, plans.count == 1 ? "" : "s",
                    nUnresolved ? [NSString stringWithFormat:@" %zu parameter%s could not be decided and still need%s fixing by hand.", nUnresolved, nUnresolved == 1 ? "" : "s", nUnresolved == 1 ? "s" : ""] : @""];
    return out;
}

- (void)fixProblemFiles:(NSArray<NSString*>*)rels inDir:(NSString*)dir {
    NSFileManager* fm = [NSFileManager defaultManager];
    NSUserDefaults* ud = [NSUserDefaults standardUserDefaults];
    NSDateFormatter* df = [NSDateFormatter new];
    df.dateFormat = @"yyyyMMdd-HHmmss";
    NSString* backupRoot = [[NSHomeDirectory() stringByAppendingPathComponent:@"Library/Application Support/SCmapper/CheckBackups"]
                            stringByAppendingPathComponent:[df stringFromDate:[NSDate date]]];
    NSMutableDictionary<NSNumber*, NSMutableArray<NSString*>*>* skipsByFile = [NSMutableDictionary dictionary];
    NSMutableArray<NSNumber*>* skipLog = [NSMutableArray array];     // file index of every skipped problem, in order
    NSMutableSet<NSNumber*>* backedUp = [NSMutableSet set];
    NSMutableSet<NSNumber*>* changedFiles = [NSMutableSet set];
    NSString* note = @"";
    BOOL stop = NO;
    NSString* pendingText = nil;                  // text from the editor that was changed by "Complete from plugin" and is not saved yet
    NSUInteger pendingFi = NSNotFound;
    NSUInteger fi = 0;
    while (fi < rels.count && !stop) {
        NSNumber* fkey = @(fi);
        NSString* rel = rels[fi];
        NSString* path = [dir stringByAppendingPathComponent:rel];
        NSMutableArray<NSString*>* skips = skipsByFile[fkey];
        if (!skips) { skips = [NSMutableArray array]; skipsByFile[fkey] = skips; }

        std::vector<std::string> pr = checkJsonFile(path);
        if (pr.empty()) { ++fi; continue; }
        NSInteger cur = -1;
        for (size_t k = 0; k < pr.size(); ++k) {
            NSString* t = [NSString stringWithUTF8String:pr[k].c_str()];
            if (!t) t = @"";
            if (![skips containsObject:t]) { cur = (NSInteger)k; break; }
        }
        if (cur < 0) { ++fi; continue; }                               // only skipped problems are left in this file
        NSString* fileText = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:nil];
        if (!fileText) { ++fi; continue; }
        NSString* text = (pendingText && pendingFi == fi) ? pendingText : fileText;
        pendingText = nil;
        NSString* msg = [NSString stringWithUTF8String:pr[(size_t)cur].c_str()];
        if (!msg) msg = @"(a text that could not be shown)";
        NSRange hit = problemRangeInText(text, msg);
        NSRange dbl = [msg rangeOfString:@"\n\n"];
        NSString* head = dbl.location != NSNotFound ? [msg substringToIndex:dbl.location] : msg;

        const CGFloat W = 900, H = 680, M = 16;
        NSWindow* w = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, W, H)
                                                  styleMask:(NSWindowStyleMaskTitled | NSWindowStyleMaskResizable)
                                                    backing:NSBackingStoreBuffered defer:NO];
        w.title = @"Fix problems in .json files";
        w.releasedWhenClosed = NO;
        w.minSize = NSMakeSize(780, 420);
        NSView* cv = w.contentView;

        const BOOL canComplete = [msg hasPrefix:@"Map number "] && [msg containsString:@" is missing: "];
        NSTextField* titleL = [NSTextField labelWithString:[NSString stringWithFormat:@"%@   (file %lu of %lu)", rel, (unsigned long)(fi + 1), (unsigned long)rels.count]];
        titleL.font = [NSFont boldSystemFontOfSize:14];
        titleL.frame = NSMakeRect(M, H - M - 20, W - 2 * M - 200, 20);
        titleL.autoresizingMask = NSViewWidthSizable | NSViewMinYMargin;
        [cv addSubview:titleL];

        NSString* skipTxt = skips.count ? [NSString stringWithFormat:@", %lu skipped", (unsigned long)skips.count] : @"";
        NSTextField* info = [NSTextField wrappingLabelWithString:
            [NSString stringWithFormat:@"%@%@\n\nProblem %ld of %lu in this file%@. The place is highlighted - edit the text, then save. Cmd+Z undoes your typing.",
             note, head, (long)(cur + 1), (unsigned long)pr.size(), skipTxt]];
        info.selectable = YES;
        info.frame = NSMakeRect(M, H - M - 20 - 8 - 84, W - 2 * M, 84);
        info.autoresizingMask = NSViewWidthSizable | NSViewMinYMargin;
        [cv addSubview:info];
        note = @"";

        const CGFloat top = M + 20 + 8 + 84 + 8, bottom = 56;
        NSScrollView* sv = [[NSScrollView alloc] initWithFrame:NSMakeRect(M, bottom, W - 2 * M, H - top - bottom)];
        sv.hasVerticalScroller = YES;
        sv.hasHorizontalScroller = YES;
        sv.borderType = NSBezelBorder;
        sv.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
        NSTextView* tv = [[NSTextView alloc] initWithFrame:NSMakeRect(0, 0, sv.contentSize.width, sv.contentSize.height)];
        tv.editable = YES;
        tv.selectable = YES;
        tv.richText = NO;
        tv.allowsUndo = YES;
        tv.automaticQuoteSubstitutionEnabled = NO;
        tv.automaticDashSubstitutionEnabled = NO;
        tv.automaticTextReplacementEnabled = NO;
        tv.automaticSpellingCorrectionEnabled = NO;
        tv.continuousSpellCheckingEnabled = NO;
        tv.font = [NSFont monospacedSystemFontOfSize:12 weight:NSFontWeightRegular];
        tv.minSize = NSMakeSize(0, sv.contentSize.height);
        tv.maxSize = NSMakeSize(CGFLOAT_MAX, CGFLOAT_MAX);
        tv.verticallyResizable = YES;
        tv.horizontallyResizable = YES;
        tv.autoresizingMask = NSViewWidthSizable;
        tv.textContainer.widthTracksTextView = NO;
        tv.textContainer.containerSize = NSMakeSize(CGFLOAT_MAX, CGFLOAT_MAX);
        tv.string = text;
        sv.documentView = tv;
        [cv addSubview:sv];

        // buttons: "back" at the left, the others right-aligned (tag 1 = save, 2 = skip problem, 3 = skip file, 4 = stop, 5 = back)
        NSButton* backB = [NSButton buttonWithTitle:@"Back to last skipped" target:self action:@selector(fixButton:)];
        backB.tag = 5;
        backB.frame = NSMakeRect(M, 14, 160, 28);
        backB.autoresizingMask = NSViewMaxXMargin | NSViewMaxYMargin;
        backB.enabled = skipLog.count > 0;
        [cv addSubview:backB];
        struct BD { NSString* t; CGFloat wd; NSInteger tag; };
        const BD bds[] = { {@"Stop", 70, 4}, {@"Skip file", 90, 3}, {@"Skip this problem", 140, 2}, {@"Save and check again  (\u2318\u21A9)", 240, 1} };
        CGFloat bx = W - M;
        for (const BD& bd : bds) {
            bx -= bd.wd;
            NSButton* b = [NSButton buttonWithTitle:bd.t target:self action:@selector(fixButton:)];
            b.tag = bd.tag;
            b.frame = NSMakeRect(bx, 14, bd.wd, 28);
            b.autoresizingMask = NSViewMinXMargin | NSViewMaxYMargin;
            if (bd.tag == 1) { b.keyEquivalent = @"\r"; b.keyEquivalentModifierMask = NSEventModifierFlagCommand; }
            [cv addSubview:b];
            bx -= 8;
        }

        // "Complete from plugin..." (tag 6): only for a problem of the type "missing id, paramId, name or value"
        NSButton* compB = [NSButton buttonWithTitle:@"Complete from plugin..." target:self action:@selector(fixButton:)];
        compB.tag = 6;
        compB.frame = NSMakeRect(W - M - 190, H - M - 24, 190, 28);
        compB.autoresizingMask = NSViewMinXMargin | NSViewMinYMargin;
        compB.enabled = canComplete;
        compB.bezelColor = canComplete ? [NSColor systemOrangeColor] : nil;          // stands out when it can be used
        [cv addSubview:compB];
        __weak id ws = self;
        __weak NSButton* wComp = compB;
        _fixCompleteBlock = ^{
            NSString* curText = tv.string;
            NSString* sum = nil;
            NSString* res = [ws completeAllInText:curText noParamIdOk:[rel.lastPathComponent hasPrefix:@"SCMap"] summary:&sum];
            if (res) {
                [tv insertText:res replacementRange:NSMakeRange(0, curText.length)];            // as typing: Cmd+Z undoes it
                const NSRange h = problemRangeInText(res, msg);
                if (h.location != NSNotFound && NSMaxRange(h) <= tv.string.length) {
                    [tv setSelectedRange:h];
                    [tv scrollRangeToVisible:h];
                    [tv showFindIndicatorForRange:h];
                }
                info.stringValue = [[(sum ?: @"") stringByAppendingString:@"\n\n"] stringByAppendingString:info.stringValue];
                wComp.enabled = NO;
                wComp.bezelColor = nil;
            }
            [w makeKeyAndOrderFront:nil];
            [w makeFirstResponder:tv];
        };

        // position and size are remembered (also between the windows of one run)
        NSString* savedFrame = [ud stringForKey:@"fixEditorFrame"];
        if (savedFrame.length) [w setFrameFromString:savedFrame]; else [w center];
        [w makeKeyAndOrderFront:nil];
        [w makeFirstResponder:tv];
        if (hit.location != NSNotFound && NSMaxRange(hit) <= text.length) {
            // short yellow flash on the place of the problem (removed again after a moment)
            [tv.layoutManager addTemporaryAttribute:NSBackgroundColorAttributeName value:[NSColor systemYellowColor] forCharacterRange:hit];
            NSTimer* flashT = [NSTimer timerWithTimeInterval:0.9 repeats:NO block:^(NSTimer* tt) {
                NSRange rr = NSIntersectionRange(hit, NSMakeRange(0, tv.string.length));
                if (rr.length) [tv.layoutManager removeTemporaryAttribute:NSBackgroundColorAttributeName forCharacterRange:rr];
            }];
            [[NSRunLoop currentRunLoop] addTimer:flashT forMode:NSRunLoopCommonModes];
            [tv setSelectedRange:hit];
            [tv scrollRangeToVisible:hit];
            [tv showFindIndicatorForRange:hit];
        } else {
            [tv setSelectedRange:NSMakeRange(0, 0)];
        }

        // Cmd+Z / Shift+Cmd+Z belong to the text in this window (the menu's Undo is the main window's)
        id mon = [NSEvent addLocalMonitorForEventsMatchingMask:NSEventMaskKeyDown handler:^NSEvent*(NSEvent* ev) {
            if (NSApp.modalWindow == w && (ev.modifierFlags & NSEventModifierFlagCommand) &&
                [ev.charactersIgnoringModifiers.lowercaseString isEqualToString:@"z"]) {
                NSUndoManager* um = tv.undoManager;
                if (ev.modifierFlags & NSEventModifierFlagShift) { if (um.canRedo) [um redo]; }
                else { if (um.canUndo) [um undo]; }
                return nil;
            }
            return ev;
        }];
        NSModalResponse r = [NSApp runModalForWindow:w];
        _fixCompleteBlock = nil;
        [NSEvent removeMonitor:mon];
        NSString* newText = [tv.string copy];
        [ud setObject:[w stringWithSavedFrame] forKey:@"fixEditorFrame"];
        [w orderOut:nil];

        if (r == 3) { ++fi; continue; }                                   // skip file
        if (r == 2) {                                                     // skip this problem
            [skips addObject:[NSString stringWithUTF8String:pr[(size_t)cur].c_str()] ?: @""];
            [skipLog addObject:fkey];
            continue;
        }
        if (r == 5) {                                                     // back to the problem that was skipped last
            NSNumber* lastFile = skipLog.lastObject;
            if (!lastFile) continue;
            [skipLog removeLastObject];
            NSMutableArray<NSString*>* ls = skipsByFile[lastFile];
            if (ls.count) [ls removeLastObject];
            fi = (NSUInteger)lastFile.unsignedIntegerValue;
            continue;
        }
        if (r != 1) {                                                     // Stop: ask first, so it is not done by a slip
            const BOOL unsavedTyping = ![newText isEqualToString:fileText];
            NSAlert* sa = [NSAlert new];
            sa.alertStyle = NSAlertStyleWarning;
            sa.messageText = @"Stop fixing?";
            sa.informativeText = [NSString stringWithFormat:@"Files that are already saved stay corrected. The problems that are left stay in the files.%@",
                                  unsavedTyping ? @"\n\nWhat you have typed in this editor and not saved is lost." : @""];
            [sa addButtonWithTitle:@"Keep fixing"];
            [sa addButtonWithTitle:@"Stop"];
            if ([sa runModal] == NSAlertSecondButtonReturn) { stop = YES; break; }
            pendingText = newText;                                        // back to the editor with the text as it was
            pendingFi = fi;
            continue;
        }
        if ([newText isEqualToString:fileText]) { note = @"Nothing was changed, so the problem is still there.\n\n"; continue; }
        if (![backedUp containsObject:fkey]) {
            NSString* bp = [backupRoot stringByAppendingPathComponent:rel];
            [fm createDirectoryAtPath:[bp stringByDeletingLastPathComponent] withIntermediateDirectories:YES attributes:nil error:nil];
            [fm removeItemAtPath:bp error:nil];
            [fm copyItemAtPath:path toPath:bp error:nil];
            [backedUp addObject:fkey];
        }
        NSError* werr = nil;
        if (![newText writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:&werr]) {
            note = @"The file could not be saved.\n\n";
            continue;
        }
        [changedFiles addObject:fkey];
    }
    NSUInteger fixedCount = 0, leftCount = 0;
    for (NSUInteger i = 0; i < rels.count; ++i) {
        BOOL clean = checkJsonFile([dir stringByAppendingPathComponent:rels[i]]).empty();
        if (clean && [changedFiles containsObject:@(i)]) ++fixedCount;
        if (!clean) ++leftCount;
    }
    NSString* st = [NSString stringWithFormat:@"Fix finished: %lu file(s) corrected, %lu still with problems.", (unsigned long)fixedCount, (unsigned long)leftCount];
    if (changedFiles.count) st = [st stringByAppendingString:@" The originals are saved (File > Manage Check Backups... removes them)."];
    [self setStatusText:st];
    if (!stop && leftCount > 0) {                                        // the editor did not close because of an error: say what is left
        NSMutableArray<NSString*>* leftNames = [NSMutableArray array];
        for (NSUInteger i = 0; i < rels.count; ++i)
            if (!checkJsonFile([dir stringByAppendingPathComponent:rels[i]]).empty()) [leftNames addObject:rels[i]];
        NSUInteger shown = MIN(leftNames.count, (NSUInteger)12);
        NSString* list = [[leftNames subarrayWithRange:NSMakeRange(0, shown)] componentsJoinedByString:@"\n"];
        if (leftNames.count > shown) list = [list stringByAppendingFormat:@"\n... (%lu in total)", (unsigned long)leftNames.count];
        NSAlert* left = [NSAlert new];
        left.alertStyle = NSAlertStyleWarning;
        left.messageText = @"Problems are still left";
        left.informativeText = [NSString stringWithFormat:
            @"The fixing is finished, but %lu file%@ still ha%@ problems (for instance because you skipped them):\n\n%@\n\n"
            @"Nothing went wrong - the editor only closes when there are no more problems to show. Run the check again to see them, then use Fix problems... again.",
            (unsigned long)leftNames.count, leftNames.count == 1 ? @"" : @"s", leftNames.count == 1 ? @"s" : @"ve", list];
        [left addButtonWithTitle:@"OK"];
        [left runModal];
    }
    if (!stop && leftCount == 0) {                                       // everything is clean: say so before going back to the main window
        NSAlert* done = [NSAlert new];
        done.alertStyle = NSAlertStyleInformational;
        done.messageText = @"No more problems";
        done.informativeText = fixedCount
            ? [NSString stringWithFormat:@"%lu file%@ corrected. Every file you checked is now free of problems.%@", (unsigned long)fixedCount, fixedCount == 1 ? @"" : @"s",
               changedFiles.count ? @"\n\nThe originals are saved (File > Manage Check Backups... removes them)." : @""]
            : @"Every file you checked is free of problems.";
        [done addButtonWithTitle:@"OK"];
        [done runModal];
    }
}

- (void)openGuide:(id)sender {                                // Help > SCmapper Guide: the guide is inside the app and opens in the browser
    NSString* path = [[NSBundle mainBundle] pathForResource:@"SCmapper Guide" ofType:@"html"];
    if (!path) {
        NSAlert* a = [NSAlert new];
        a.messageText = @"The guide was not found";
        a.informativeText = @"SCmapper Guide.html is missing from the app. Build the app again with rebuild.sh.";
        [a addButtonWithTitle:@"OK"];
        [a runModal];
        return;
    }
    [[NSWorkspace sharedWorkspace] openURL:[NSURL fileURLWithPath:path]];
}

- (void)menuHelpToggle:(id)sender {                         // Cmd+/ : same as clicking the ? button
    _helpBtn.state = (_helpBtn.state == NSControlStateValueOn) ? NSControlStateValueOff : NSControlStateValueOn;
    [self helpToggled:nil];
}

- (void)helpToggled:(id)sender {
    _helpOn = (_helpBtn.state == NSControlStateValueOn);
    [[NSUserDefaults standardUserDefaults] setBool:_helpOn forKey:@"helpOn"];
    _helpLast = nil;
    [self updateHelpButtonLook];
    [self setHelpText:_helpOn ? kHelpDefault : @""];
}

- (void)updateHelpButtonLook {
    _helpBtn.bezelColor = _helpOn ? scHex(0xF2A65A) : nil;
    _helpBtn.attributedTitle = [[NSAttributedString alloc] initWithString:@"?" attributes:@{
        NSFontAttributeName: [NSFont boldSystemFontOfSize:13],
        NSForegroundColorAttributeName: _helpOn ? scHex(0x1C1D21) : [NSColor labelColor] }];
}

- (void)setupHelp:(CGFloat)W H:(CGFloat)H {
    NSView* c = _window.contentView;
    [[NSUserDefaults standardUserDefaults] registerDefaults:@{ @"helpOn": @YES }];
    _helpOn = [[NSUserDefaults standardUserDefaults] boolForKey:@"helpOn"];
    _helpTexts = [NSMapTable weakToStrongObjectsMapTable];

    _helpBtn = [NSButton buttonWithTitle:@"?" target:self action:@selector(helpToggled:)];
    [_helpBtn setButtonType:NSButtonTypePushOnPushOff];
    _helpBtn.bezelStyle = NSBezelStyleRounded;
    _helpBtn.state = _helpOn ? NSControlStateValueOn : NSControlStateValueOff;
    [self updateHelpButtonLook];
    _helpBtn.frame = NSMakeRect(750, H - 66, 34, 32);
    _helpBtn.autoresizingMask = NSViewMinYMargin;
    [c addSubview:_helpBtn];
    {   // a small grey line above the buttons of the top bar
        NSTextField* disc = [NSTextField labelWithString:@"SCmapper is not made by or affiliated with Softube."];
        disc.font = [NSFont systemFontOfSize:11];
        disc.textColor = [NSColor tertiaryLabelColor];
        disc.frame = NSMakeRect(22, H - 30, 360, 14);
        disc.autoresizingMask = NSViewMinYMargin;
        [c addSubview:disc];
    }

    const CGFloat boxX = 790, boxW = (W - 224 - 8) - boxX;
    NSBox* box = [[NSBox alloc] initWithFrame:NSMakeRect(boxX, H - 76, boxW, 52)];
    box.boxType = NSBoxCustom;
    box.borderType = NSLineBorder;
    box.titlePosition = NSNoTitle;
    box.cornerRadius = 5;
    box.borderColor = [NSColor separatorColor];
    box.fillColor = [NSColor controlBackgroundColor];
    box.contentViewMargins = NSZeroSize;
    box.autoresizingMask = NSViewWidthSizable | NSViewMinYMargin;
    [c addSubview:box];

    _helpLabel = [NSTextField wrappingLabelWithString:@""];
    _helpLabel.font = [NSFont systemFontOfSize:11];
    _helpLabel.textColor = [NSColor labelColor];
    _helpLabel.selectable = NO;
    _helpLabel.maximumNumberOfLines = 3;
    _helpLabel.lineBreakMode = NSLineBreakByWordWrapping;
    _helpLabel.autoresizingMask = NSViewWidthSizable;
    [box.contentView addSubview:_helpLabel];
    [self setHelpText:_helpOn ? kHelpDefault : @""];

    void (^reg)(id, NSString*) = ^(id v, NSString* t) { if (v) [self->_helpTexts setObject:t forKey:v]; };
    reg(_openPluginBtn, @"Open a VST3 plugin (.vst3) and read its parameters. You then edit them here and save a .json file. Shortcut: Cmd+O.");
    reg(_openJsonBtn, @"Open an existing .json mapping file to edit it. Nothing in the file changes until you save. Shortcut: Shift+Cmd+O.");
    reg(_filterField, @"Show only the table rows that match the text (id, name, displayName, mapsTo). Cmd+F jumps here, Esc clears it.");
    reg(_learnBtn, @"LEARN: opens a panel with the Console 1 controls of this map's mapType. Click a control, then move the matching control in the plugin window: the parameter you moved gets that mapsTo. The values in the table are not changed while LEARN is open, and the plugin's controls go back to them when LEARN is closed. Option-click a control to clear it. Needs the plugin GUI, which is opened for you.");
    reg(_guiBtn, @"Open or close the plugin's own window. Moving a control there changes the value in the table, and the other way round. With an opened .json the app looks for the plugin in the VST3 folders. Shortcut: Cmd+G.");
    reg(_helpBtn, @"Turn this help line on or off. Shortcut: Cmd+/.");
    reg(_undoBtn, @"Undo the last change. Shortcut: Cmd+Z.");
    reg(_redoBtn, @"Redo the change you just undid. Shortcut: Shift+Cmd+Z.");
    reg(_restoreBtn, @"Go back to an earlier version of this map. Every time a changed map is saved over the old file, the old version is kept (the newest 20). You choose a version, it opens in the editor, and nothing on disk changes until you press Save.");
    reg(_resetBtn, @"Sets every value in this map (or in all maps for this plugin) back to the plugin's own default value. You choose first, and it can be undone. Console 1 sets the map's values when it loads the plugin, so this gives the plugin's normal start sound. On Comp and Shape maps External S/C is left as it is, so it keeps receiving the side-chain from Console 1.");
    reg(_completeBtn, @"Some parameters are missing id, paramId, name or value (yellow cells). This fills them in from the plugin's own parameter list - you see what will be filled in before anything changes. A missing value is suggested from the plugin's default value. The button disappears when everything is filled in.");
    reg(_saveBtn, @"Save all maps to the SCMaps folder. Greyed out when nothing has changed since the file was opened or saved. The app warns first if something looks wrong, for instance the same mapsTo used twice. Shortcut: Cmd+S.");
    reg(_vendorLabel, @"The plugin's vendor, as the plugin reports it. It is only shown here and is not written to the file.");
    reg(_nameLabel, @"The plugin (or the .json file) that is open.");
    reg(_idLabel, @"The plugin's id (pluginId) as it is written to the file.");
    reg(_status, @"Messages about what the app has just done.");
    reg(_plusBtn, @"Add a new map. You choose its mapType first, then whether it starts from the plugin's defaults or from the shown map's values.");
    reg(_mapCopyBtn, @"Copy everything in this map. Paste map keeps the target map's mapName and displayName.");
    reg(_mapPasteBtn, @"Replace everything in this map (except its mapName and displayName) with the copied map.");
    reg(_tabScroll, @"One tab per map. Scroll sideways when there are many.");
    reg(_lastIdLabel, @"last id: only parameters up to this id are shown and saved. 999 is the highest id Console 1 can use (998 with FakeThreshold). Type, drag up and down, or use the arrows. Locked when FakeThreshold is ticked. With an opened .json, open the plugin GUI first: then it can be raised above the file's last id to add the plugin's other parameters.");
    reg(_lastIdField, @"last id: only parameters up to this id are shown and saved. 999 is the highest id Console 1 can use (998 with FakeThreshold). Type, drag up and down, or use the arrows. Locked when FakeThreshold is ticked. With an opened .json, open the plugin GUI first: then it can be raised above the file's last id to add the plugin's other parameters.");
    reg(_lastIdStepper, @"last id: only parameters up to this id are shown and saved. 999 is the highest id Console 1 can use (998 with FakeThreshold). Type, drag up and down, or use the arrows. Locked when FakeThreshold is ticked. With an opened .json, open the plugin GUI first: then it can be raised above the file's last id to add the plugin's other parameters.");
    NSString* tMapName = @"mapName: the name of this map (the tab name). It must be unique in the file. New maps get DefaultEQ, DefaultShape and so on.";
    NSString* tMapType = @"mapType: which Console 1 section this map is for (Pre, Filter, Shape, EQ, Comp or Drive). Changing it clears the mapsTo choices.";
    NSString* tDispName = @"displayName: the plugin's name as Console 1 shows it. Empty = the plugin's own name. Two maps with the same mapType cannot share it.";
    NSString* tShort = @"displayNameShort: a shorter version of the displayName. The default is the first 10 characters of the displayName.";
    NSString* tMakeup = @"autoMakeup: optional automatic makeup setting for Console 1's display (0, 0.25, 0.5, 0.75 or 1). Blank = the line is not written.";
    NSString* tColl = @"collectionId: groups plugins from the same maker. SSX_COLLECTION_CONSOLE1_ is put in front when saving. Capitals, no spaces. Filled in automatically for known vendors.";
    reg(_mapNameField, tMapName); reg(_mapTypePopup, tMapType); reg(_displayNameField, tDispName);
    reg(_shortNameField, tShort); reg(_autoMakeupPopup, tMakeup); reg(_collectionIdField, tColl);
    reg(_estimateCurvesCheck, @"estimateDisplayCurves: lets Console 1 estimate the display curves for this plugin (writes estimateDisplayCurves: true).");
    reg(_estimateGrCheck, @"estimateGrMeter: lets Console 1 estimate a gain reduction meter (writes estimateGrMeter: true). Only possible for mapType Comp.");
    reg(_fakeThresholdCheck, @"FakeThreshold: adds a virtual parameter FakeThreshold last in the list and writes externalThreshold 1.0 (locks \"last id\"). Mostly used to control the threshold of 1176-style compressors instead of using both input and output. Can also act as headroom, like shift_input gain in Pre.");
    NSString* tMeters = @"meters: the plugin's meters (read-only parameters and gain reduction). They can only be edited for Comp and Shape maps. Tick one to use it as the map's meter reduction.";
    reg(_meterLabel, tMeters); reg(_meterTable, tMeters);
    reg(_meterAddBtn, @"Add a meter to this map. Only for Comp and Shape maps.");
    reg(_meterDelBtn, @"Delete the selected meter. Only for Comp and Shape maps.");
    for (NSView* v in c.subviews) {          // the labels above the fields
        if (![v isKindOfClass:[NSTextField class]]) continue;
        NSString* t = ((NSTextField*)v).stringValue;
        if ([t isEqualToString:@"mapName"]) reg(v, tMapName);
        else if ([t isEqualToString:@"mapType"]) reg(v, tMapType);
        else if ([t isEqualToString:@"displayName"]) reg(v, tDispName);
        else if ([t isEqualToString:@"displayNameShort"]) reg(v, tShort);
        else if ([t isEqualToString:@"autoMakeup"]) reg(v, tMakeup);
        else if ([t isEqualToString:@"collectionId"]) reg(v, tColl);
    }

    _window.acceptsMouseMovedEvents = YES;
    __weak AppDelegate* ws = self;
    _helpMonitor = [NSEvent addLocalMonitorForEventsMatchingMask:NSEventMaskMouseMoved
                                                         handler:^NSEvent*(NSEvent* ev) { [ws helpMouseMoved:ev]; return ev; }];
}

- (BOOL)applicationShouldTerminateAfterLastWindowClosed:(NSApplication*)a { return YES; }

// Closing the window or choosing Quit with something unsaved: ask first
- (BOOL)confirmQuitWithUnsaved {
    if (_quitConfirmed || ![self hasUnsavedChanges]) return YES;
    NSAlert* al = [NSAlert new];
    al.alertStyle = NSAlertStyleWarning;
    al.messageText = @"Not saved";
    al.informativeText = _hasSnapshot
        ? @"The open file has changes that have not been saved.\n\nIf you quit now, the changes are lost."
        : @"The open plugin has not been saved as a .json file.\n\nIf you quit now, it is lost.";
    [al addButtonWithTitle:@"Cancel"];
    [al addButtonWithTitle:@"Quit without saving"];
    return [al runModal] == NSAlertSecondButtonReturn;
}

- (NSApplicationTerminateReply)applicationShouldTerminate:(NSApplication*)sender {
    if (![self confirmQuitWithUnsaved]) return NSTerminateCancel;
    _quitConfirmed = YES;
    return NSTerminateNow;
}

// The close button of the main window: ask first, so "Cancel" keeps the window (and the app) as it was
- (BOOL)windowShouldClose:(NSWindow*)sender {
    if (sender != _window) return YES;
    if (![self confirmQuitWithUnsaved]) return NO;
    _quitConfirmed = YES;                                       // the app quits when the last window closes: do not ask twice
    return YES;
}

- (void)setStatusText:(NSString*)s { _status.stringValue = s; _status.toolTip = s; [_status display]; }

- (void)setButtonsEnabled:(BOOL)on {
    _openPluginBtn.enabled = on;
    _openJsonBtn.enabled = on;
    _saveBtn.enabled = on && [self hasUnsavedChanges];
}

// Save is only available when something has changed since the file was opened or saved; Restore needs a saved file.
- (void)updateSaveButton {
    _saveBtn.enabled = [self hasUnsavedChanges];
    _restoreBtn.enabled = _filePath != nil;
}

// The highest id "last id" may be raised to: the map's own highest id, or the plugin's when the file was checked against the plugin
- (long long)effectiveMaxId:(const Entry&)e {
    long long m = maxParamId(e);
    if (!(_hasPluginDefaults || _extParams.empty() || e.pluginId != _extPluginId)) m = MAX(m, (long long)_extParams.back().id);
    return MIN(m, kConsoleMaxId - (e.fakeThreshold ? 1 : 0));          // Console 1 cannot use ids above 999
}

// Sets "last id". Above the map's own highest id the plugin's remaining parameters are brought into the map first.
- (void)setLastId:(long long)v forEntry:(Entry&)e {
    if (v > kConsoleMaxId) v = kConsoleMaxId;
    if (v > maxParamId(e) && !_hasPluginDefaults && !_extParams.empty() && e.pluginId == _extPluginId) {
        long long have = maxParamId(e);
        for (const Param& pp : _extParams) {
            if (pp.id <= have) continue;
            Param n;
            n.id = pp.id; n.paramId = pp.paramId; n.name = pp.name; n.value = pp.value;
            e.params.push_back(n);
        }
    }
    e.hasIdLimit = (v < maxParamId(e));
    e.idLimit = v;
}

- (void)updateLastIdField {
    BOOL has = !_entries.empty() && !_entries[_cur].params.empty();
    BOOL canEdit = has && !_entries[_cur].fakeThreshold;      // locked while FakeThreshold is ticked
    _lastIdField.enabled = canEdit;
    _lastIdStepper.enabled = canEdit;
    if (!has) {
        _lastIdField.stringValue = @"";
        _lastIdLabel.stringValue = @"last id";
        return;
    }
    const Entry& e = _entries[_cur];
    long long maxId = [self effectiveMaxId:e];
    long long shownId = e.hasIdLimit ? e.idLimit : maxParamId(e);
    _lastIdField.stringValue = [NSString stringWithFormat:@"%lld", shownId];
    _lastIdLabel.stringValue = [NSString stringWithFormat:@"last id (max %lld)", maxId];
    _lastIdStepper.minValue = 0;
    _lastIdStepper.maxValue = (double)maxId;
    _lastIdStepper.integerValue = (NSInteger)shownId;
}

- (void)lastIdStepped:(id)sender {
    if (_entries.empty() || _entries[_cur].params.empty()) return;
    Entry& e = _entries[_cur];
    long long maxId = [self effectiveMaxId:e];
    long long before = e.hasIdLimit ? e.idLimit : maxParamId(e);      // where the arrows started from
    long long delta = (long long)_lastIdStepper.integerValue - before;   // +1 / -1 (0 at the ends)
    [_window makeFirstResponder:nil];                         // commit a number that is still being typed
    long long now = e.hasIdLimit ? e.idLimit : maxParamId(e);
    long long v = now + delta;
    if (v < 0) v = 0;
    if (v > maxId) v = maxId;
    [self setLastId:v forEntry:e];
    [_table reloadData];
    [self setStatusText:[NSString stringWithFormat:
        @"Showing ids 0-%lld (%zu of %zu parameters). Only these are written to the file.",
        v, visibleParamCount(e), e.params.size()]];
    [self updateLastIdField];
    [self noteChange];
}

// Dragging the "last id" field up/down: one id per few pixels, the whole drag is one undo step
- (void)lastIdDragBegin {
    [_window makeFirstResponder:nil];                           // commit a number that is still being typed
    _lastIdDragChanged = NO;
}

- (void)lastIdDragStep:(NSInteger)delta {
    if (_entries.empty() || _entries[_cur].params.empty() || _entries[_cur].fakeThreshold) return;
    Entry& e = _entries[_cur];
    long long maxId = [self effectiveMaxId:e];
    long long now = e.hasIdLimit ? e.idLimit : maxParamId(e);
    long long v = now + (long long)delta;
    if (v < 0) v = 0;
    if (v > maxId) v = maxId;
    if (v == now) return;
    [self setLastId:v forEntry:e];
    _lastIdDragChanged = YES;
    [_table reloadData];
    [self setStatusText:[NSString stringWithFormat:
        @"Showing ids 0-%lld (%zu of %zu parameters). Only these are written to the file.",
        v, visibleParamCount(e), e.params.size()]];
    [self updateLastIdField];
}

- (void)lastIdDragEnd {
    if (!_lastIdDragChanged) return;
    _lastIdDragChanged = NO;
    [self noteChange];
}

- (void)updateNameLabel {
    if (_entries.empty()) return;
    const Entry& e0 = _entries[_cur];
    NSString* nm = [NSString stringWithUTF8String:(e0.displayName.empty() ? e0.pluginName : e0.displayName).c_str()];
    if (!nm) nm = @"";
    if (!e0.displayName.empty() && !e0.pluginName.empty())
        nm = [NSString stringWithFormat:@"%@ (%s.vst3)", nm, e0.pluginName.c_str()];
    _nameLabel.stringValue = nm;
}

- (void)refreshPanel {
    BOOL has = !_entries.empty();
    _mapNameField.enabled = has;
    _mapTypePopup.enabled = has;
    NSString* mn = has ? [NSString stringWithUTF8String:_entries[_cur].mapName.c_str()] : @"Default";
    _mapNameField.stringValue = mn ? mn : @"Default";
    NSInteger sel = kDefaultMapTypeIndex;
    if (has) {
        sel = -1;   // a mapType in a loaded file that is not one of the six is kept until the user chooses
        for (NSInteger i = 0; i < kMapTypeCount; ++i)
            if (_entries[_cur].mapType == kMapTypes[i]) sel = i;
    }
    [_mapTypePopup selectItemAtIndex:sel];
    _shortNameField.enabled = has;
    NSString* sn = has ? [NSString stringWithUTF8String:effectiveShortName(_entries[_cur]).c_str()] : @"";
    _shortNameField.stringValue = sn ? sn : @"";
    _displayNameField.enabled = has;
    NSString* dnv = has ? [NSString stringWithUTF8String:(_entries[_cur].displayName.empty() ? _entries[_cur].pluginName : _entries[_cur].displayName).c_str()] : @"";
    _displayNameField.stringValue = dnv ? dnv : @"";
    [self updateLastIdField];
    [self refreshExtraPanel];
}

- (void)refreshExtraPanel {
    BOOL has = !_entries.empty();
    _autoMakeupPopup.enabled = has;
    _collectionIdField.enabled = has;
    _estimateCurvesCheck.enabled = has;
    _fakeThresholdCheck.enabled = has;
    if (!has) {
        _fakeThresholdCheck.state = NSControlStateValueOff;
        [_autoMakeupPopup selectItemAtIndex:0];
        _collectionIdField.stringValue = @"";
        _estimateCurvesCheck.state = NSControlStateValueOff;
        _estimateGrCheck.state = NSControlStateValueOff;
        _estimateGrCheck.enabled = NO;
        return;
    }
    Entry& e = _entries[_cur];
    NSInteger sel = 0;
    if (!e.autoMakeup.empty()) {
        sel = -1;   // a value in a loaded file that is not in the menu is kept until the user chooses
        for (NSInteger k = 0; k < kAutoMakeupCount; ++k)
            if (e.autoMakeup == kAutoMakeupValues[k]) sel = k + 1;
    }
    [_autoMakeupPopup selectItemAtIndex:sel];
    NSString* cid = [NSString stringWithUTF8String:e.collectionId.c_str()];
    _collectionIdField.stringValue = cid ? cid : @"";
    _estimateCurvesCheck.state = e.estimateDisplayCurves ? NSControlStateValueOn : NSControlStateValueOff;
    BOOL comp = ([self currentMapTypeIndex] == kCompMapTypeIndex);
    // GRMEM_FIX: the choice is remembered when mapType is changed away from Comp (it is only written to the file with Comp)
    _estimateGrCheck.enabled = comp;
    _estimateGrCheck.state = (comp && e.estimateGrMeter) ? NSControlStateValueOn : NSControlStateValueOff;
    _fakeThresholdCheck.state = e.fakeThreshold ? NSControlStateValueOn : NSControlStateValueOff;
}

// ---------- Menu bar ----------

// The text field that is being edited (if any): Undo/Redo then belong to the typing in it
- (NSUndoManager*)fieldUndoManager {
    NSResponder* fr = _window.firstResponder;
    if ([fr isKindOfClass:[NSTextView class]] && ((NSTextView*)fr).isFieldEditor)
        return ((NSTextView*)fr).undoManager;
    return nil;
}

- (void)menuUndo:(id)sender {
    NSUndoManager* um = [self fieldUndoManager];
    if (um && um.canUndo) { [um undo]; return; }
    if (_undoBtn.enabled) [self undoChange:nil];
}

- (void)menuRedo:(id)sender {
    NSUndoManager* um = [self fieldUndoManager];
    if (um && um.canRedo) { [um redo]; return; }
    if (_redoBtn.enabled) [self redoChange:nil];
}

- (BOOL)validateMenuItem:(NSMenuItem*)item {
    SEL a = item.action;
    if (a == @selector(openPlugin:) || a == @selector(openJson:)) return _openPluginBtn.enabled;
    if (a == @selector(save:)) return _saveBtn.enabled;
    if (a == @selector(saveAs:)) return !_entries.empty();
    if (a == @selector(restoreBackup:)) return _filePath != nil;
    if (a == @selector(toggleGui:)) return _guiBtn.enabled;
    if (a == @selector(completeFromPlugin:) || a == @selector(resetValuesToPlugin:)) return !_entries.empty();
    if (a == @selector(menuUndo:)) { NSUndoManager* um = [self fieldUndoManager]; return (um && um.canUndo) || _undoBtn.enabled; }
    if (a == @selector(menuRedo:)) { NSUndoManager* um = [self fieldUndoManager]; return (um && um.canRedo) || _redoBtn.enabled; }
    return YES;
}

// ---------- Undo / redo ----------

- (BOOL)hasIncompleteParams {
    for (const Entry& e : _entries) {
        const size_t vis = visibleParamCount(e);
        for (size_t i = 0; i < vis; ++i) if (!missingFieldsText(e.params[i], _noParamIdOk).empty()) return YES;
    }
    return NO;
}

- (void)updateUndoButtons {
    _completeBtn.hidden = ![self hasIncompleteParams];
    [self updateSaveButton];
    _resetBtn.enabled = !_entries.empty();
    const BOOL has = !_entries.empty() && !_history.empty();
    _undoBtn.enabled = has && _hpos > 0;
    _redoBtn.enabled = has && _hpos + 1 < (NSInteger)_history.size();
}

// Start a new history (a plugin or a .json file has just been opened)
- (void)resetHistory {
    _history.clear();
    _hpos = 0;
    if (!_entries.empty()) {
        Snapshot sn;
        sn.entries = _entries;
        sn.cur = _cur;
        _history.push_back(sn);
        _baseKey = stateKey(_entries);
    }
    [self updateUndoButtons];
}

// Call after a change: if anything is different from the state that is shown, it becomes a new step
- (void)noteChange {
    [self updateLearnButtons];
    if (_entries.empty() || _history.empty()) return;
    std::string k = stateKey(_entries);
    if (k == _baseKey) return;
    _history.erase(_history.begin() + _hpos + 1, _history.end());     // a new change ends the redo chain
    Snapshot sn;
    sn.entries = _entries;
    sn.cur = _cur;
    _history.push_back(sn);
    _hpos = (NSInteger)_history.size() - 1;
    _baseKey = k;
    [self updateUndoButtons];
}

- (void)restoreHistoryTo:(NSInteger)pos showMap:(NSInteger)cur {
    _hpos = pos;
    _entries = _history[(size_t)pos].entries;
    _cur = MAX((NSInteger)0, MIN(cur, (NSInteger)_entries.size() - 1));
    _baseKey = stateKey(_entries);
    [self refreshView];
    [self updateUndoButtons];
}

- (void)undoChange:(id)sender {
    [_window makeFirstResponder:nil];          // finishes (and records) something that is being typed
    if (_history.empty() || _hpos <= 0) return;
    const NSInteger showMap = _history[(size_t)_hpos].cur;      // the map where the change was made
    [self restoreHistoryTo:_hpos - 1 showMap:showMap];
    [self setStatusText:@"Undone."];
}

- (void)redoChange:(id)sender {
    [_window makeFirstResponder:nil];
    if (_history.empty() || _hpos + 1 >= (NSInteger)_history.size()) return;
    const NSInteger showMap = _history[(size_t)_hpos + 1].cur;
    [self restoreHistoryTo:_hpos + 1 showMap:showMap];
    [self setStatusText:@"Redone."];
}

- (void)autoMakeupChanged:(id)sender {
    if (_entries.empty()) return;
    NSInteger i = _autoMakeupPopup.indexOfSelectedItem;
    _entries[_cur].autoMakeup = (i >= 1 && i <= kAutoMakeupCount) ? kAutoMakeupValues[i - 1] : "";
    [self noteChange];
}

- (void)estimateChanged:(id)sender {
    if (_entries.empty()) return;
    if (sender == _estimateCurvesCheck)
        _entries[_cur].estimateDisplayCurves = (_estimateCurvesCheck.state == NSControlStateValueOn);
    else if (sender == _estimateGrCheck)
        _entries[_cur].estimateGrMeter = (_estimateGrCheck.state == NSControlStateValueOn) &&
                                      ([self currentMapTypeIndex] == kCompMapTypeIndex);
    [self noteChange];
}

- (void)fakeThresholdChanged:(id)sender {
    if (_entries.empty()) return;
    [_window makeFirstResponder:nil];
    _entries[_cur].fakeThreshold = (_fakeThresholdCheck.state == NSControlStateValueOn);
    BOOL lowered = NO;
    if (_entries[_cur].fakeThreshold) {                       // FakeThreshold gets the id after the last one, and ids stop at 999
        const long long shown = _entries[_cur].hasIdLimit ? _entries[_cur].idLimit : maxParamId(_entries[_cur]);
        if (shown >= kConsoleMaxId) { [self setLastId:kConsoleMaxId - 1 forEntry:_entries[_cur]]; lowered = YES; }
    }
    [_table reloadData];
    [self updateLastIdField];
    [self setStatusText:_entries[_cur].fakeThreshold
        ? (lowered ? @"FakeThreshold added as the last parameter (id 999). \"last id\" was lowered to 998, because Console 1 cannot use ids above 999."
                   : @"FakeThreshold added as the last parameter. \"last id\" is locked while it is ticked.")
        : @"FakeThreshold removed."];
    [self noteChange];
}

// ---------- Maps (tabs) ----------

- (void)rebuildTabs {
    for (NSView* v in [_tabStrip.subviews copy]) [v removeFromSuperview];
    const BOOL has = !_entries.empty();
    _mapCopyBtn.enabled = has;
    _mapPasteBtn.enabled = has && _hasClip;
    _plusBtn.hidden = !has;
    if (!has) return;
    if (_cur < 0 || _cur >= (NSInteger)_entries.size()) _cur = 0;

    const BOOL canClose = _entries.size() > 1;
    const CGFloat h = 26, closeW = canClose ? 18 : 0, pad = 12, gap = 4;
    NSFont* font = [NSFont systemFontOfSize:[NSFont systemFontSize]];
    const CGFloat avail = _tabScroll.frame.size.width;

    CGFloat x = 0;
    NSRect selectedFrame = NSZeroRect;
    for (size_t i = 0; i < _entries.size(); ++i) {
        NSString* t = [NSString stringWithUTF8String:_entries[i].mapName.c_str()];
        if (!t) t = @"";
        const CGFloat tw = ceil([t sizeWithAttributes:@{ NSFontAttributeName: font }].width);
        const CGFloat w = MIN(tw, 170) + pad * 2 + closeW;      // every tab keeps its size
        NSButton* b = [[NSButton alloc] initWithFrame:NSMakeRect(x, 0, w, h)];
        [b setButtonType:NSButtonTypePushOnPushOff];
        b.bezelStyle = NSBezelStyleRegularSquare;
        b.title = t;
        b.lineBreakMode = NSLineBreakByTruncatingTail;
        b.state = ((NSInteger)i == _cur) ? NSControlStateValueOn : NSControlStateValueOff;
        b.font = ((NSInteger)i == _cur) ? [NSFont boldSystemFontOfSize:[NSFont systemFontSize]] : font;
        if ((NSInteger)i == _cur) {
            b.bezelColor = scHex(0xF2A65A);
            NSMutableParagraphStyle* tps = [NSMutableParagraphStyle new];
            tps.alignment = NSTextAlignmentCenter;
            tps.lineBreakMode = NSLineBreakByTruncatingTail;
            b.attributedTitle = [[NSAttributedString alloc] initWithString:t attributes:@{
                NSFontAttributeName: b.font, NSForegroundColorAttributeName: scHex(0x1C1D21), NSParagraphStyleAttributeName: tps }];
        }
        b.tag = (NSInteger)i;
        b.target = self;
        b.action = @selector(tabSelected:);
        [_tabStrip addSubview:b];
        if ((NSInteger)i == _cur) selectedFrame = b.frame;
        if (canClose) {
            NSButton* xb = [[NSButton alloc] initWithFrame:NSMakeRect(x + w - 17, h - 17, 15, 15)];
            xb.bordered = NO;
            xb.title = @"\u2715";
            xb.font = [NSFont systemFontOfSize:9];
            xb.attributedTitle = [[NSAttributedString alloc] initWithString:@"\u2715" attributes:@{
                NSFontAttributeName: xb.font,
                NSForegroundColorAttributeName: ((NSInteger)i == _cur) ? scHex(0x1C1D21) : [NSColor secondaryLabelColor] }];
            xb.tag = (NSInteger)i;
            xb.target = self;
            xb.action = @selector(closeTab:);
            [_tabStrip addSubview:xb];
        }
        x += w + gap;
    }
    const CGFloat tabsW = MAX(0.0, x - gap);
    _tabStrip.frame = NSMakeRect(0, 0, MAX(tabsW, avail), 28);
    if (tabsW <= avail) {
        [_tabScroll.contentView scrollToPoint:NSZeroPoint];
        [_tabScroll reflectScrolledClipView:_tabScroll.contentView];
    } else {
        [_tabStrip scrollRectToVisible:NSInsetRect(selectedFrame, -40, 0)];   // keep the shown tab in view
    }
    // "+" follows the last tab, and stays at the end of the row when the tabs scroll
    _plusBtn.frame = NSMakeRect(_tabScroll.frame.origin.x + MIN(tabsW, avail) + gap, _tabScroll.frame.origin.y, 34, 26);
}

- (void)tabSelected:(NSButton*)sender {
    NSInteger i = sender.tag;
    if (i < 0 || i >= (NSInteger)_entries.size() || i == _cur) { [self rebuildTabs]; return; }
    [_window makeFirstResponder:nil];          // commit what is being typed in the map that is left
    _cur = i;
    [self refreshView];
}

- (void)closeTab:(NSButton*)sender {
    NSInteger i = sender.tag;
    if (_entries.size() <= 1 || i < 0 || i >= (NSInteger)_entries.size()) return;
    [_window makeFirstResponder:nil];
    NSAlert* a = [NSAlert new];
    a.alertStyle = NSAlertStyleWarning;
    a.messageText = @"Delete this map?";
    a.informativeText = [NSString stringWithFormat:
        @"The map \"%s\" and everything in it will be deleted.\n\nUndo brings it back until you open another file.", _entries[(size_t)i].mapName.c_str()];
    [a addButtonWithTitle:@"Delete"];      // first button = the default one (Return)
    [a addButtonWithTitle:@"Cancel"];      // Esc also chooses Cancel
    if ([a runModal] != NSAlertFirstButtonReturn) return;
    _entries.erase(_entries.begin() + i);
    if (_cur > i) --_cur;
    else if (_cur == i && _cur >= (NSInteger)_entries.size()) _cur = (NSInteger)_entries.size() - 1;
    [self refreshView];
    [self setStatusText:@"Map deleted."];
    [self noteChange];
}

- (void)addMap:(id)sender {
    if (_entries.empty()) return;
    [_window makeFirstResponder:nil];
    Entry fresh = _entries[_cur];                          // by default: a copy of the map that is shown
    // Step 1: which mapType?
    NSInteger shownType = [self currentMapTypeIndex];
    NSPopUpButton* typePop = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(0, 0, 220, 26) pullsDown:NO];
    [typePop addItemsWithTitles:mapTypeTitles()];
    [typePop selectItemAtIndex:(shownType >= 0 && shownType < kMapTypeCount) ? shownType : kDefaultMapTypeIndex];
    {
        NSAlert* a = [NSAlert new];
        a.alertStyle = NSAlertStyleInformational;
        a.messageText = @"New map";
        a.informativeText = @"Which mapType should the new map have?";
        a.accessoryView = typePop;
        [a addButtonWithTitle:_hasPluginDefaults ? @"Next" : @"Create"];
        [a addButtonWithTitle:@"Cancel"];
        if ([a runModal] != NSAlertFirstButtonReturn) return;
    }
    NSInteger newType = typePop.indexOfSelectedItem;
    if (newType < 0 || newType >= kMapTypeCount) newType = kDefaultMapTypeIndex;
    bool typeChanged = (_entries[_cur].mapType != kMapTypes[newType]);
    // Step 2: which values?
    if (_hasPluginDefaults) {
        NSAlert* a = [NSAlert new];
        a.alertStyle = NSAlertStyleInformational;
        a.messageText = @"New map";
        a.informativeText = typeChanged
            ? @"Which values should the new map start with?\n\nThe mapType is different from the shown map, so the mapsTo choices are cleared if you copy the values from the shown map."
            : @"Which values should the new map start with?";
        [a addButtonWithTitle:@"Plugin defaults"];
        [a addButtonWithTitle:@"Values from the shown map"];
        [a addButtonWithTitle:@"Cancel"];
        NSModalResponse r = [a runModal];
        if (r == NSAlertThirdButtonReturn) return;
        if (r == NSAlertFirstButtonReturn) fresh = _pluginDefaults;
    } else {                                                 // an opened .json: there are no plugin defaults at hand, so the plugin is read when they are wanted
        NSAlert* a = [NSAlert new];
        a.alertStyle = NSAlertStyleInformational;
        a.messageText = @"New map";
        a.informativeText = typeChanged
            ? @"Which values should the new map start with?\n\n\"Plugin defaults\" gives an empty map: the plugin's own values and no mapsTo choices. The mapType is different from the shown map, so the mapsTo choices are cleared if you copy the values from the shown map."
            : @"Which values should the new map start with?\n\n\"Plugin defaults\" gives an empty map: the plugin's own values and no mapsTo choices.";
        [a addButtonWithTitle:@"Plugin defaults"];
        [a addButtonWithTitle:@"Values from the shown map"];
        [a addButtonWithTitle:@"Cancel"];
        const NSModalResponse r = [a runModal];
        if (r == NSAlertThirdButtonReturn) return;
        if (r == NSAlertFirstButtonReturn) {
            if (![self ensureGuiPlugin]) return;
            Entry pe;
            std::string err;
            if (!loadPlugin(_pluginPath, _pluginClass, pe, err)) {
                NSAlert* ea = [NSAlert new];
                ea.alertStyle = NSAlertStyleWarning;
                ea.messageText = @"Could not read the plugin";
                ea.informativeText = [NSString stringWithUTF8String:err.c_str()] ?: @"Unknown error";
                [ea addButtonWithTitle:@"OK"];
                [ea runModal];
                return;
            }
            std::map<unsigned long long, const Param*> byPid;
            std::map<long long, const Param*> byId;
            std::map<std::string, std::vector<const Param*>> byName;
            for (const Param& pp : pe.params) { byPid[pp.paramId] = &pp; byId[pp.id] = &pp; byName[pp.name].push_back(&pp); }
            for (Param& pp : fresh.params) {
                pp.mapsTo.clear();
                std::string how, why;
                const Param* cand = matchPluginParam(pp, byPid, byId, byName, how, why);
                if (cand) { pp.value = cand->value; pp.missValue = false; }
            }
            fresh.fake.mapsTo.clear();
            for (Meter& m : fresh.meters) m.useMapsTo = false;
            fresh.estimateGrMeter = false;
        }
    }
    if (fresh.mapType != kMapTypes[newType]) {
        fresh.mapType = kMapTypes[newType];
        for (Param& pp : fresh.params) pp.mapsTo.clear();
        fresh.fake.mapsTo.clear();
        for (Meter& m : fresh.meters) m.useMapsTo = false;
        if (fresh.mapType != "SSX_TYPE_CONSOLE1_COMPRESSOR") fresh.estimateGrMeter = false;
    }
    fresh.mapName = newMapNameFor(_entries, newType, -1);
    fresh.displayName = uniqueDisplayName(_entries, effectiveDisplayName(fresh), fresh.mapType);   // the displayName gets a number too (displayNameShort is not changed)
    _entries.push_back(fresh);
    _cur = (NSInteger)_entries.size() - 1;
    [self refreshView];
    [self setStatusText:[NSString stringWithFormat:@"Added the map \"%s\".", fresh.mapName.c_str()]];
    [self noteChange];
}

- (void)doCopyMap:(id)sender {
    if (_entries.empty()) return;
    [_window makeFirstResponder:nil];
    _clip = _entries[_cur];
    _hasClip = YES;
    _mapPasteBtn.enabled = YES;
    [self setStatusText:[NSString stringWithFormat:@"Copied the map \"%s\". Open another tab and use Paste map.", _clip.mapName.c_str()]];
}

- (void)doPasteMap:(id)sender {
    if (_entries.empty() || !_hasClip) return;
    [_window makeFirstResponder:nil];
    NSAlert* a = [NSAlert new];
    a.alertStyle = NSAlertStyleWarning;
    a.messageText = @"Paste into this map?";
    a.informativeText = [NSString stringWithFormat:
        @"Everything in \"%s\" except its mapName and displayName is replaced by the copied map \"%s\" (including mapType and mapsTo choices, and lines that are not shown).",
        _entries[_cur].mapName.c_str(), _clip.mapName.c_str()];
    [a addButtonWithTitle:@"Cancel"];
    [a addButtonWithTitle:@"Paste"];
    if ([a runModal] != NSAlertSecondButtonReturn) return;
    Entry n = _clip;
    n.mapName = _entries[_cur].mapName;
    n.displayName = _entries[_cur].displayName;      // displayName must stay unique
    _entries[_cur] = n;
    [self refreshView];
    [self setStatusText:@"Pasted."];
    [self noteChange];
}

- (void)mapTypeChanged:(id)sender {
    if (_entries.empty()) return;
    NSInteger i = _mapTypePopup.indexOfSelectedItem;
    if (i < 0 || i >= kMapTypeCount) return;
    if (_entries[_cur].mapType == kMapTypes[i]) return;

    size_t used = 0;
    for (const Param* pp : allParams(_entries[_cur])) if (!pp->mapsTo.empty()) ++used;
    if (used > 0) {
        NSAlert* a = [NSAlert new];
        a.alertStyle = NSAlertStyleWarning;
        a.messageText = @"Change mapType?";
        a.informativeText = [NSString stringWithFormat:
            @"The mapsTo choices belong to the selected mapType. Changing it clears the mapsTo choice for %zu parameter(s).", used];
        [a addButtonWithTitle:@"Change"];
        [a addButtonWithTitle:@"Cancel"];
        if ([a runModal] != NSAlertFirstButtonReturn) {
            [_mapTypePopup selectItemAtIndex:[self currentMapTypeIndex]];
            return;
        }
        for (Param& pp : _entries[_cur].params) pp.mapsTo.clear();
        _entries[_cur].fake.mapsTo.clear();
    }
    {
        NSInteger oldIdx = [self currentMapTypeIndex];
        bool autoName = isAutoMapName(_entries[_cur].mapName, oldIdx);
        _entries[_cur].mapType = kMapTypes[i];
        if (autoName) {                                    // the name follows the mapType (a name typed by hand is left alone)
            _entries[_cur].mapName = newMapNameFor(_entries, i, _cur);
            NSString* mn = [NSString stringWithUTF8String:_entries[_cur].mapName.c_str()];
            _mapNameField.stringValue = mn ? mn : @"";
            [self rebuildTabs];
        }
    }
    [self refreshExtraPanel];                              // estimateGrMeter is only possible with Comp
    [self refreshMeters];
    [_table reloadData];
    [self noteChange];
}

- (void)controlTextDidChange:(NSNotification*)n {
    if (_entries.empty()) return;
    if (n.object == _mapNameField) {
        // only a free, non-empty name is taken over while typing; the check is finished when editing ends
        std::string nm = toStd([_mapNameField.stringValue stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]]);
        if (!nm.empty() && !mapNameUsed(_entries, nm, _cur)) { _entries[_cur].mapName = nm; [self rebuildTabs]; }
    }
    else if (n.object == _shortNameField) _entries[_cur].displayNameShort = toStd(_shortNameField.stringValue);
    else if (n.object == _collectionIdField) {
        NSText* ed = n.userInfo[@"NSFieldEditor"];
        NSString* cur = ed ? ed.string : _collectionIdField.stringValue;
        NSString* fixed = normalizeCollectionId(cur);
        if (![fixed isEqualToString:cur]) {
            if (ed) {
                NSUInteger loc = ed.selectedRange.location;
                if (loc > cur.length) loc = cur.length;
                NSUInteger newLoc = normalizeCollectionId([cur substringToIndex:loc]).length;
                ed.string = fixed;
                ed.selectedRange = NSMakeRange(MIN(newLoc, fixed.length), 0);
            } else {
                _collectionIdField.stringValue = fixed;
            }
        }
        _entries[_cur].collectionId = toStd(fixed);
    }
}

- (void)controlTextDidEndEditing:(NSNotification*)n {
    [self endEditingImpl:n];
    [self noteChange];
    [_window.undoManager removeAllActions];     // the typing history belongs to one field only
}

- (void)endEditingImpl:(NSNotification*)n {
    if (_entries.empty()) return;
    NSCharacterSet* ws = [NSCharacterSet whitespaceAndNewlineCharacterSet];
    if (n.object == _mapNameField) {
        std::string want = toStd([_mapNameField.stringValue stringByTrimmingCharactersInSet:ws]);
        if (!want.empty() && mapNameUsed(_entries, want, _cur)) {
            NSAlert* a = [NSAlert new];
            a.alertStyle = NSAlertStyleWarning;
            a.messageText = @"mapName already used";
            a.informativeText = [NSString stringWithFormat:
                @"\"%s\" is used by another map. Every map needs its own mapName.\n\nThe previous name \"%s\" has been kept.",
                want.c_str(), _entries[_cur].mapName.c_str()];
            [a addButtonWithTitle:@"OK"];
            [a runModal];
        }
        NSString* shownName = [NSString stringWithUTF8String:_entries[_cur].mapName.c_str()];   // empty or used = the name from before
        _mapNameField.stringValue = shownName ? shownName : @"Default";
        [self rebuildTabs];
    } else if (n.object == _shortNameField) {
        NSString* t = [_shortNameField.stringValue stringByTrimmingCharactersInSet:ws];
        if (t.length == 0) {                 // empty goes back to the default (first half of the plugin name)
            _entries[_cur].displayNameShort = "";
            NSString* d = [NSString stringWithUTF8String:effectiveShortName(_entries[_cur]).c_str()];
            t = d ? d : @"";
            _entries[_cur].displayNameShort = toStd(t);
        } else {
            _entries[_cur].displayNameShort = toStd(t);
        }
        _shortNameField.stringValue = t;
    } else if (n.object == _displayNameField) {
        Entry& e = _entries[_cur];
        std::string oldName = e.displayName.empty() ? e.pluginName : e.displayName;
        bool shortFollows = (effectiveShortName(e) == defaultShortName(oldName));   // short name was never changed by hand
        std::string newName = toStd([_displayNameField.stringValue stringByTrimmingCharactersInSet:ws]);
        if (newName.empty())                                                        // empty = back to the plugin's own name
            newName = e.defaultDisplayName.empty() ? e.pluginName : e.defaultDisplayName;
        if (displayNameUsed(_entries, newName, e.mapType, _cur)) {
            NSAlert* a = [NSAlert new];
            a.alertStyle = NSAlertStyleWarning;
            a.messageText = @"displayName already used";
            a.informativeText = [NSString stringWithFormat:
                @"\"%s\" is used by another map with the same mapType. Maps of the same mapType need different displayNames.\n\nThe previous name \"%s\" has been kept.",
                newName.c_str(), oldName.c_str()];
            [a addButtonWithTitle:@"OK"];
            [a runModal];
            NSString* keep = [NSString stringWithUTF8String:oldName.c_str()];
            _displayNameField.stringValue = keep ? keep : @"";
            return;
        }
        e.displayName = newName;
        NSString* shown = [NSString stringWithUTF8String:newName.c_str()];
        _displayNameField.stringValue = shown ? shown : @"";
        if (shortFollows) {
            e.displayNameShort = defaultShortName(newName);
            NSString* sn2 = [NSString stringWithUTF8String:e.displayNameShort.c_str()];
            _shortNameField.stringValue = sn2 ? sn2 : @"";
        }
        [self updateNameLabel];
    } else if (n.object == _lastIdField) {
        Entry& e = _entries[_cur];
        long long maxId = [self effectiveMaxId:e];
        NSString* t = [_lastIdField.stringValue stringByTrimmingCharactersInSet:ws];
        long long v = maxParamId(e);                           // empty = show everything again
        BOOL ok = YES;
        if (t.length > 0) {
            NSRegularExpression* re = [NSRegularExpression regularExpressionWithPattern:@"^[0-9]{1,9}$" options:0 error:nil];
            if ([re numberOfMatchesInString:t options:0 range:NSMakeRange(0, t.length)] == 1) {
                v = t.longLongValue;
                if (v > maxId) ok = NO;
            } else {
                ok = NO;
            }
        }
        if (!ok) {
            NSAlert* a = [NSAlert new];
            a.alertStyle = NSAlertStyleWarning;
            a.messageText = @"Invalid last id";
            a.informativeText = [NSString stringWithFormat:
                @"\"%@\" is not allowed.\n\n"
                @"Enter a whole number from 0 to %lld. Ids above the number are hidden and are not written to the file. "
                @"You can raise the number again later to bring them back.\n\n"
                @"The previous number has been kept.", t, maxId];
            [a addButtonWithTitle:@"OK"];
            [a runModal];
        } else {
            [self setLastId:v forEntry:e];
            [_table reloadData];
            [self setStatusText:[NSString stringWithFormat:
                @"Showing ids 0-%lld (%zu of %zu parameters). Only these are written to the file.",
                v, visibleParamCount(e), e.params.size()]];
        }
        [self updateLastIdField];
    }
}

- (void)refreshView {
    if (_entries.empty()) {
        _vendorLabel.stringValue = @"";
        _nameLabel.stringValue = @"No plugin or file loaded";
        _idLabel.stringValue = @"";
    } else {
        const Entry& e0 = _entries[_cur];
        NSString* nm = [NSString stringWithUTF8String:(e0.displayName.empty() ? e0.pluginName : e0.displayName).c_str()];
        NSString* pid = [NSString stringWithUTF8String:_entries[_cur].pluginId.c_str()];
        NSString* vd = [NSString stringWithUTF8String:_entries[_cur].vendor.c_str()];
        NSString* sf = (e0.displayName.empty() || e0.pluginName.empty()) ? @"" :
                       [NSString stringWithFormat:@"%s.vst3", e0.pluginName.c_str()];
        _vendorLabel.stringValue = vd ? vd : @"";
        if (!nm) nm = @"";
        if (sf.length) nm = [NSString stringWithFormat:@"%@ (%@)", nm, sf];
        _nameLabel.stringValue = nm;
        _idLabel.stringValue = pid ? pid : @"";
    }
    [self updateSaveButton];
    _guiBtn.enabled = !_entries.empty();
    _learnBtn.enabled = !_entries.empty();
    [self rebuildTabs];
    [self updateUndoButtons];
    [self refreshPanel];
    [self refreshMeters];
    [self guiSyncValues];
    [_table reloadData];
    if (!_entries.empty() && !_entries[_cur].params.empty()) [_table scrollRowToVisible:0];
}

// ---------- Meters ----------

// ---------- Plugin GUI (window) ----------

// With a .json open: find the plugin file it refers to (VST3 folders, or the user points to it). YES = _pluginPath is ready.
- (BOOL)ensureGuiPlugin {
    if (_entries.empty()) return NO;
    if (_hasPluginDefaults) return _pluginPath != nil;
    const std::string pid = _entries[_cur].pluginId;
    NSString* want = [NSString stringWithUTF8String:pid.c_str()];
    if (!want) want = @"";
    if (_pluginPath && [_guiLocatedId isEqualToString:want]) return YES;

    [self setStatusText:@"Looking for the plugin in the VST3 folders ..."];
    int idx = -1;
    NSString* found = findPluginByName(_entries[_cur].pluginName, pid, idx);
    if (!found) {
        NSAlert* a = [NSAlert new];
        a.alertStyle = NSAlertStyleWarning;
        a.messageText = @"Plugin not found";
        a.informativeText = [NSString stringWithFormat:
            @"The plugin \"%s\" that this file refers to was not found in the VST3 folders (/Library/Audio/Plug-Ins/VST3 and ~/Library/Audio/Plug-Ins/VST3).\n\nYou can look for it yourself.",
            _entries[_cur].pluginName.c_str()];
        [a addButtonWithTitle:@"Locate..."];
        [a addButtonWithTitle:@"OK"];
        if ([a runModal] != NSAlertFirstButtonReturn) { [self setStatusText:@"The plugin was not found - no plugin GUI."]; return NO; }
        NSString* chosen = [self chooseFileWithPrompt:@"Locate the plugin"
                                             location:@"/Library/Audio/Plug-Ins/VST3"
                                            extension:@"vst3"];
        if (!chosen) { [self setStatusText:@"No plugin chosen - no plugin GUI."]; return NO; }
        int i = findAudioClassIndex(chosen, pid);
        if (i < 0) {
            NSAlert* b = [NSAlert new];
            b.alertStyle = NSAlertStyleWarning;
            b.messageText = @"Not the right plugin";
            b.informativeText = @"The file you chose does not contain the plugin this .json refers to (the pluginId does not match), so the plugin GUI cannot be shown.";
            [b addButtonWithTitle:@"OK"];
            [b runModal];
            [self setStatusText:@"Wrong plugin - no plugin GUI."];
            return NO;
        }
        found = chosen; idx = i;
    }
    _pluginPath = found;
    _pluginClass = idx;
    _guiLocatedId = want;
    [self checkParamsAgainstPlugin];
    return YES;
}

// Compares the parameters of the opened .json with the plugin that was just found (paramId, name and id = place in the plugin's list).
// Parameters that only exist in the plugin are not a problem (the file may be cut short with "last id").
- (void)checkParamsAgainstPlugin {
    if (_entries.empty() || !_pluginPath) return;
    const std::string pid = _entries[_cur].pluginId;
    Entry pe;
    std::string err;
    if (!loadPlugin(_pluginPath, _pluginClass, pe, err)) return;        // (this also fills the Parameter Type column)
    std::map<unsigned long long, const Param*> byPid;
    for (const Param& pp : pe.params) byPid[pp.paramId] = &pp;

    std::map<std::string, int> seen;
    size_t checked = 0, missing = 0, renamed = 0, moved = 0, shown = 0;
    NSMutableString* ex = [NSMutableString string];
    for (const Entry& e : _entries) {
        if (e.pluginId != pid) continue;
        for (const Param& p : e.params) {
            if (p.missId || p.missParamId || p.missName || p.missValue) continue;
            std::string key = std::to_string(p.id) + "/" + std::to_string(p.paramId);
            if (seen.count(key)) continue;
            seen[key] = 1;
            ++checked;
            auto it = byPid.find(p.paramId);
            NSString* line = nil;
            if (it == byPid.end()) {
                ++missing;
                line = [NSString stringWithFormat:@"id %lld, paramId %llu \"%s\": not found in the plugin", p.id, p.paramId, p.name.c_str()];
            } else {
                if (it->second->name != p.name) {
                    ++renamed;
                    line = [NSString stringWithFormat:@"id %lld, paramId %llu: file says \"%s\", plugin says \"%s\"",
                            p.id, p.paramId, p.name.c_str(), it->second->name.c_str()];
                }
                if (it->second->id != p.id) {
                    ++moved;
                    if (!line) line = [NSString stringWithFormat:@"id %lld, paramId %llu \"%s\": the plugin has it at id %lld",
                                       p.id, p.paramId, p.name.c_str(), it->second->id];
                }
            }
            if (line && shown < 6) { [ex appendFormat:@"\u2022 %@\n", line]; ++shown; }
        }
    }
    _extParams.clear();
    if (checked == 0) return;
    if (missing + renamed + moved == 0) {
        _extParams = pe.params;
        _extPluginId = pid;
        long long fileMax = maxParamId(_entries[_cur]);
        NSString* more = (!_extParams.empty() && (long long)_extParams.back().id > fileMax)
            ? [NSString stringWithFormat:@" \"last id\" can now be raised to %lld to add the plugin's other parameters.", (long long)_extParams.back().id] : @"";
        [self setStatusText:[NSString stringWithFormat:@"Checked %zu parameters against the plugin: all match.%@", checked, more]];
        [self updateLastIdField];
        [_table reloadData];
        return;
    }
    NSMutableString* msg = [NSMutableString stringWithFormat:@"Checked %zu parameters in the file against the plugin:\n", checked];
    if (missing) [msg appendFormat:@"\u2022 %zu not found in the plugin (paramId missing)\n", missing];
    if (renamed) [msg appendFormat:@"\u2022 %zu with a different name\n", renamed];
    if (moved) [msg appendFormat:@"\u2022 %zu where the id differs from the plugin's order\n", moved];
    [msg appendFormat:@"\nExamples:\n%@", ex];
    [msg appendString:@"\nThe plugin may have been updated since the file was made. Nothing in the file has been changed.\n\"Fix from plugin...\" shows what it would correct (id and name, found by paramId) and changes nothing until you press Apply."];
    NSAlert* a = [NSAlert new];
    a.alertStyle = NSAlertStyleWarning;
    a.messageText = @"The file and the plugin differ";
    a.informativeText = msg;
    [a addButtonWithTitle:@"OK"];
    [a addButtonWithTitle:@"Fix from plugin..."];
    const NSModalResponse resp = [a runModal];
    [self setStatusText:[NSString stringWithFormat:@"Checked %zu parameters: %zu not found, %zu renamed, %zu with another id.", checked, missing, renamed, moved]];
    [_table reloadData];
    if (resp == NSAlertSecondButtonReturn) [self fixFromPlugin:pe pluginId:pid];
}

// "Fix from plugin...": puts id and name back to the plugin's own values for every parameter whose paramId is found in the plugin.
// Nothing else is touched (mapsTo, values, knobMode...). A parameter whose paramId is not in the plugin, or that shares its paramId with
// another parameter of the same map, is left alone and listed. Everything is shown first; nothing happens until "Apply" (and nothing is saved).
- (void)fixFromPlugin:(const Entry&)pe pluginId:(const std::string&)pid {
    std::map<unsigned long long, const Param*> byPid;
    for (const Param& pp : pe.params) byPid[pp.paramId] = &pp;
    struct IdFix { size_t ei, pi; const Param* cand; };
    std::vector<IdFix> fixes;
    NSMutableString* okText = [NSMutableString string];
    NSMutableString* badText = [NSMutableString string];
    size_t nBad = 0;
    NSInteger firstMap = -1;
    for (size_t ei = 0; ei < _entries.size(); ++ei) {
        const Entry& e = _entries[ei];
        if (e.pluginId != pid) continue;
        std::map<unsigned long long, int> cnt;
        for (const Param& p : e.params) if (!p.missParamId) cnt[p.paramId]++;
        NSString* mapPrefix = _entries.size() > 1 ? [NSString stringWithFormat:@"Map \"%s\": ", e.mapName.c_str()] : @"";
        for (size_t pi = 0; pi < e.params.size(); ++pi) {
            const Param& p = e.params[pi];
            if (p.missId || p.missParamId || p.missName || p.missValue) continue;
            auto it = byPid.find(p.paramId);
            if (it == byPid.end()) {
                ++nBad;
                [badText appendFormat:@"%@id %lld, paramId %llu \"%s\": the paramId is not in the plugin - not touched\n", mapPrefix, p.id, p.paramId, p.name.c_str()];
                continue;
            }
            const Param* c = it->second;
            const bool idDiff = c->id != p.id, nameDiff = c->name != p.name;
            if (!idDiff && !nameDiff) continue;
            if (cnt[p.paramId] > 1) {
                ++nBad;
                [badText appendFormat:@"%@id %lld, paramId %llu \"%s\": the paramId is used by more than one parameter in this map - not touched\n", mapPrefix, p.id, p.paramId, p.name.c_str()];
                continue;
            }
            if (firstMap < 0) firstMap = (NSInteger)ei;
            NSMutableArray<NSString*>* parts = [NSMutableArray array];
            if (idDiff) [parts addObject:[NSString stringWithFormat:@"id %lld -> %lld", p.id, c->id]];
            if (nameDiff) [parts addObject:[NSString stringWithFormat:@"name \"%s\" -> \"%s\"", p.name.c_str(), c->name.c_str()]];
            [okText appendFormat:@"%@paramId %llu:  %@\n", mapPrefix, p.paramId, [parts componentsJoinedByString:@",  "]];
            fixes.push_back({ei, pi, c});
        }
    }
    NSMutableString* report = [NSMutableString string];
    if (okText.length) [report appendFormat:@"WILL BE CORRECTED (%zu parameter%s)\n\n%@\n", fixes.size(), fixes.size() == 1 ? "" : "s", okText];
    if (badText.length) [report appendFormat:@"LEFT ALONE (%zu parameter%s)\n\n%@\n", nBad, nBad == 1 ? "" : "s", badText];
    NSScrollView* sv = [[NSScrollView alloc] initWithFrame:NSMakeRect(0, 0, 640, 300)];
    sv.hasVerticalScroller = YES;
    sv.borderType = NSBezelBorder;
    NSTextView* tv = [[NSTextView alloc] initWithFrame:NSMakeRect(0, 0, 640, 300)];
    tv.editable = NO;
    tv.selectable = YES;
    tv.font = [NSFont monospacedSystemFontOfSize:11 weight:NSFontWeightRegular];
    tv.minSize = NSMakeSize(0, 300);
    tv.maxSize = NSMakeSize(CGFLOAT_MAX, CGFLOAT_MAX);
    tv.verticallyResizable = YES;
    tv.horizontallyResizable = NO;
    tv.autoresizingMask = NSViewWidthSizable;
    tv.textContainer.widthTracksTextView = YES;
    tv.string = report.length ? report : @"Nothing to correct.";
    sv.documentView = tv;
    NSAlert* a = [NSAlert new];
    a.alertStyle = NSAlertStyleInformational;
    a.messageText = @"Fix from plugin";
    a.informativeText = @"Only id and name are changed, found by paramId. mapsTo, values and everything else stay as they are. Nothing is saved until you press Save.";
    a.accessoryView = sv;
    if (fixes.empty()) {
        [a addButtonWithTitle:@"OK"];
        [a runModal];
        [self setStatusText:@"Nothing could be corrected from the plugin."];
        return;
    }
    [a addButtonWithTitle:@"Apply"];
    [a addButtonWithTitle:@"Cancel"];
    if ([a runModal] != NSAlertFirstButtonReturn) { [self setStatusText:@"Cancelled - nothing was changed."]; return; }
    for (const IdFix& f : fixes) {
        Param& p = _entries[f.ei].params[f.pi];
        p.id = f.cand->id;
        p.name = f.cand->name;
    }
    [self noteChange];
    [self updateUndoButtons];
    [self updateLastIdField];
    [_table reloadData];
    [self setStatusText:[NSString stringWithFormat:@"Corrected %zu parameter%s from the plugin (Undo brings the old values back).%@", fixes.size(), fixes.size() == 1 ? "" : "s",
                         nBad ? [NSString stringWithFormat:@" %zu left alone.", nBad] : @""]];
}

// Edit > Complete Missing Fields from Plugin...: fills in what is missing (id, paramId, name, value) from the plugin's own parameter list.
// The plugin is looked up like for the plugin GUI. Everything is shown first and only done after "Apply"; nothing is saved.
- (void)completeFromPlugin:(id)sender {
    [_window makeFirstResponder:nil];
    if (_entries.empty()) return;
    if ([self refuseSoftubeFile]) return;
    const std::string pluginId = _entries[_cur].pluginId;
    size_t todo = 0;
    for (const Entry& e : _entries) {
        if (e.pluginId != pluginId) continue;
        const size_t vis = visibleParamCount(e);
        for (size_t i = 0; i < vis; ++i) if (!missingFieldsText(e.params[i], _noParamIdOk).empty()) ++todo;
    }
    if (todo == 0) { [self setStatusText:@"Nothing is missing - every parameter is complete."]; return; }
    if (![self ensureGuiPlugin]) return;
    Entry pe;
    std::string err;
    if (!loadPlugin(_pluginPath, _pluginClass, pe, err)) {
        NSAlert* a = [NSAlert new];
        a.alertStyle = NSAlertStyleWarning;
        a.messageText = @"Could not read the plugin";
        a.informativeText = [NSString stringWithUTF8String:err.c_str()] ?: @"Unknown error";
        [a addButtonWithTitle:@"OK"];
        [a runModal];
        return;
    }
    std::map<unsigned long long, const Param*> byPid;
    std::map<long long, const Param*> byId;
    std::map<std::string, std::vector<const Param*>> byName;
    for (const Param& pp : pe.params) { byPid[pp.paramId] = &pp; byId[pp.id] = &pp; byName[pp.name].push_back(&pp); }

    std::vector<CompleteFix> fixes;
    NSMutableString* okText = [NSMutableString string];
    NSMutableString* badText = [NSMutableString string];
    size_t nFields = 0, nUnresolved = 0;
    NSInteger firstMap = -1;                // the first map with something missing
    for (size_t ei = 0; ei < _entries.size(); ++ei) {
        const Entry& e = _entries[ei];
        if (e.pluginId != pluginId) continue;
        NSString* mapPrefix = _entries.size() > 1 ? [NSString stringWithFormat:@"Map \"%s\": ", e.mapName.c_str()] : @"";
        const size_t vis = visibleParamCount(e);
        for (size_t pi = 0; pi < vis; ++pi) {
            const Param& p = e.params[pi];
            if (missingFieldsText(p, _noParamIdOk).empty()) continue;
            if (firstMap < 0) firstMap = (NSInteger)ei;
            NSString* label;
            if (!p.missName) label = [NSString stringWithFormat:@"%@\"%s\"", mapPrefix, p.name.c_str()];
            else if (!p.missId) label = [NSString stringWithFormat:@"%@id %lld", mapPrefix, p.id];
            else label = [NSString stringWithFormat:@"%@parameter number %zu", mapPrefix, pi + 1];
            std::string how, why;
            const Param* cand = matchPluginParam(p, byPid, byId, byName, how, why);
            if (!cand) {
                ++nUnresolved;
                [badText appendFormat:@"%@: %s\n", label, why.c_str()];
                continue;
            }
            CompleteFix f;
            f.ei = ei; f.pi = pi; f.cand = cand; f.how = how;
            NSMutableArray<NSString*>* parts = [NSMutableArray array];
            if (p.missId) { f.fillId = true; [parts addObject:[NSString stringWithFormat:@"id %lld", cand->id]]; }
            if (p.missParamId && !_noParamIdOk) { f.fillPid = true; [parts addObject:[NSString stringWithFormat:@"paramId %llu", cand->paramId]]; }
            if (p.missName) { f.fillName = true; [parts addObject:[NSString stringWithFormat:@"name \"%s\"", cand->name.c_str()]]; }
            if (p.missValue) { f.fillValue = true; [parts addObject:[NSString stringWithFormat:@"value %s (the plugin's default)", num(cand->value).c_str()]]; }
            fixes.push_back(f);
            nFields += parts.count;
            [okText appendFormat:@"%@:  %@     [found by %s]\n", label, [parts componentsJoinedByString:@", "], how.c_str()];
        }
    }

    NSMutableString* report = [NSMutableString string];
    if (okText.length) [report appendFormat:@"WILL BE FILLED IN (%zu field%s)\n\n%@\n", nFields, nFields == 1 ? "" : "s", okText];
    if (badText.length) [report appendFormat:@"CANNOT BE DECIDED (%zu parameter%s) - they stay yellow\n\n%@\n", nUnresolved, nUnresolved == 1 ? "" : "s", badText];

    NSScrollView* sv = [[NSScrollView alloc] initWithFrame:NSMakeRect(0, 0, 640, 300)];
    sv.hasVerticalScroller = YES;
    sv.borderType = NSBezelBorder;
    NSTextView* tv = [[NSTextView alloc] initWithFrame:NSMakeRect(0, 0, 640, 300)];
    tv.editable = NO;
    tv.selectable = YES;
    tv.font = [NSFont monospacedSystemFontOfSize:11 weight:NSFontWeightRegular];
    tv.minSize = NSMakeSize(0, 300);
    tv.maxSize = NSMakeSize(CGFLOAT_MAX, CGFLOAT_MAX);
    tv.verticallyResizable = YES;
    tv.horizontallyResizable = NO;
    tv.autoresizingMask = NSViewWidthSizable;
    tv.textContainer.widthTracksTextView = YES;
    tv.string = report;
    sv.documentView = tv;

    if (firstMap >= 0 && firstMap != _cur) { _cur = firstMap; [self refreshView]; }      // so the yellow cells are visible behind the dialog
    NSAlert* a = [NSAlert new];
    a.alertStyle = fixes.empty() ? NSAlertStyleWarning : NSAlertStyleInformational;
    a.messageText = @"Complete from plugin";
    a.informativeText = [NSString stringWithFormat:@"Plugin: %s\nA value that is filled in is the plugin's own default value - please check it. Nothing is saved until you press Save.",
                         _entries[_cur].pluginName.c_str()];
    a.accessoryView = sv;
    if (fixes.empty()) {
        [a addButtonWithTitle:@"OK"];
        [a runModal];
        [self setStatusText:@"Nothing could be completed from the plugin."];
        return;
    }
    [a addButtonWithTitle:@"Apply"];
    [a addButtonWithTitle:@"Cancel"];
    if ([a runModal] != NSAlertFirstButtonReturn) { [self setStatusText:@"Cancelled - nothing was changed."]; return; }

    for (const CompleteFix& f : fixes) {
        Param& p = _entries[f.ei].params[f.pi];
        if (f.fillId) { p.id = f.cand->id; p.missId = false; }
        if (f.fillPid) { p.paramId = f.cand->paramId; p.missParamId = false; }
        if (f.fillName) { p.name = f.cand->name; p.missName = false; }
        if (f.fillValue) { p.value = f.cand->value; p.missValue = false; }
    }
    [self noteChange];
    [self updateUndoButtons];
    [self updateLastIdField];
    [_table reloadData];
    [self setStatusText:[NSString stringWithFormat:@"Filled in %zu field%s from the plugin.%@", nFields, nFields == 1 ? "" : "s",
                         nUnresolved ? [NSString stringWithFormat:@" %zu parameter%s could not be decided (yellow).", nUnresolved, nUnresolved == 1 ? "" : "s"] : @""]];
}

- (void)resetValuesToPlugin:(id)sender {
    [_window makeFirstResponder:nil];
    if (_entries.empty()) return;
    if ([self refuseSoftubeFile]) return;
    const std::string pluginId = _entries[_cur].pluginId;
    NSMutableArray<NSNumber*>* same = [NSMutableArray array];            // the maps of this plugin
    for (size_t i = 0; i < _entries.size(); ++i) if (_entries[i].pluginId == pluginId) [same addObject:@(i)];
    if (![self ensureGuiPlugin]) return;
    Entry pe;
    std::string err;
    if (!loadPlugin(_pluginPath, _pluginClass, pe, err)) {
        NSAlert* ea = [NSAlert new];
        ea.alertStyle = NSAlertStyleWarning;
        ea.messageText = @"Could not read the plugin";
        ea.informativeText = [NSString stringWithUTF8String:err.c_str()] ?: @"Unknown error";
        [ea addButtonWithTitle:@"OK"];
        [ea runModal];
        return;
    }
    std::map<unsigned long long, const Param*> byPid;
    std::map<long long, const Param*> byId;
    std::map<std::string, std::vector<const Param*>> byName;
    for (const Param& pp : pe.params) { byPid[pp.paramId] = &pp; byId[pp.id] = &pp; byName[pp.name].push_back(&pp); }

    NSAlert* a = [NSAlert new];
    a.alertStyle = NSAlertStyleWarning;
    a.messageText = @"Reset values to the plugin's defaults?";
    a.informativeText = [NSString stringWithFormat:@"Every value is set to the plugin's own default value (%s). Console 1 sets a map's values when it loads the plugin, so a start preset you made by changing values is lost.\n\nIt can be undone, and nothing is saved until you press Save.",
                         _entries[_cur].pluginName.c_str()];
    [a addButtonWithTitle:@"This map"];
    if (same.count > 1) [a addButtonWithTitle:[NSString stringWithFormat:@"All %lu maps", (unsigned long)same.count]];
    [a addButtonWithTitle:@"Cancel"];
    const NSModalResponse r = [a runModal];
    const BOOL all = same.count > 1 && r == NSAlertSecondButtonReturn;
    if (!(r == NSAlertFirstButtonReturn || all)) { [self setStatusText:@"Cancelled - nothing was changed."]; return; }

    size_t changed = 0, unchanged = 0, unmatched = 0, kept = 0;
    for (NSNumber* n in same) {
        const size_t ei = (size_t)n.unsignedLongValue;
        if (!all && (NSInteger)ei != _cur) continue;
        Entry& e = _entries[ei];
        const size_t vis = visibleParamCount(e);
        const bool keepSc = e.mapType == "SSX_TYPE_CONSOLE1_COMPRESSOR" || e.mapType == "SSX_TYPE_CONSOLE1_SHAPE";
        for (size_t pi = 0; pi < vis; ++pi) {
            Param& p = e.params[pi];
            std::string how, why;
            const Param* cand = matchPluginParam(p, byPid, byId, byName, how, why);
            if (!cand) { ++unmatched; continue; }
            if (keepSc && !p.missValue && isExternalSidechainName(p.name)) { ++kept; continue; }      // External S/C stays as it is
            if (!p.missValue && p.value == cand->value) { ++unchanged; continue; }
            p.value = cand->value;
            p.missValue = false;
            ++changed;
        }
    }
    [self noteChange];
    [self updateUndoButtons];
    [_table reloadData];
    [self setStatusText:[NSString stringWithFormat:@"Reset %zu value%s to the plugin's defaults (%zu already were).%@%@", changed, changed == 1 ? "" : "s", unchanged,
                         kept ? @" External S/C was left as it is." : @"",
                         unmatched ? [NSString stringWithFormat:@" %zu parameter%s could not be matched to the plugin and %s left as they were.", unmatched, unmatched == 1 ? "" : "s", unmatched == 1 ? "was" : "were"] : @""]];
}

- (void)saveAs:(id)sender {
    _saveAsAsked = YES;
    [self save:nil];
    _saveAsAsked = NO;
}

// File > Restore from Backup...: an earlier version of the open map is opened in the editor. Nothing on disk changes until Save.
- (void)restoreBackup:(id)sender {
    [_window makeFirstResponder:nil];
    if (!_filePath) { [self setStatusText:@"Open a map first."]; return; }
    NSArray<NSString*>* list = scBackupList(_filePath);
    if (list.count == 0) {
        NSAlert* na = [NSAlert new];
        na.alertStyle = NSAlertStyleInformational;
        na.messageText = @"No backups yet";
        na.informativeText = [NSString stringWithFormat:@"%@ has not been overwritten yet. A backup is made each time a changed map is saved over the old file.", _filePath.lastPathComponent];
        [na addButtonWithTitle:@"OK"];
        [na runModal];
        return;
    }
    NSDateFormatter* inF = scBackupStamp();
    NSDateFormatter* outF = [NSDateFormatter new];
    outF.dateStyle = NSDateFormatterMediumStyle;
    outF.timeStyle = NSDateFormatterMediumStyle;
    NSPopUpButton* pop = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(0, 0, 320, 26) pullsDown:NO];
    for (NSString* f in list) {
        NSDate* d = [inF dateFromString:[f stringByDeletingPathExtension]];
        [pop addItemWithTitle:d ? [outF stringFromDate:d] : f];
    }
    NSAlert* a = [NSAlert new];
    a.alertStyle = NSAlertStyleInformational;
    a.messageText = @"Restore from backup";
    a.informativeText = [NSString stringWithFormat:@"Choose an earlier version of %@. It is opened in the editor; the file is not changed until you press Save, and the version that is on disk then is kept as a backup.", _filePath.lastPathComponent];
    a.accessoryView = pop;
    [a addButtonWithTitle:@"Restore"];
    [a addButtonWithTitle:@"Cancel"];
    if ([a runModal] != NSAlertFirstButtonReturn) return;
    NSString* bf = [scBackupDir(_filePath.lastPathComponent) stringByAppendingPathComponent:list[(NSUInteger)pop.indexOfSelectedItem]];
    NSString* target = _filePath;
    NSString* when = pop.titleOfSelectedItem;
    [self openJsonAtPath:bf];
    if (![_filePath isEqualToString:bf]) return;                 // cancelled or could not be read
    _filePath = target;
    _noParamIdOk = [target.lastPathComponent hasPrefix:@"SCMap"];
    _savedSnapshot.clear();                                      // not saved yet
    [self refreshView];
    [self reloadPluginList];
    [self setStatusText:[NSString stringWithFormat:@"Restored the version from %@. Press Save to keep it - the version on disk is backed up first.", when]];
}

// An SCMap... file is Softube's own format: its plugin id is not a VST3 id, so everything that needs the VST3 plugin is switched off for it.
- (BOOL)refuseSoftubeFile {
    if (!_noParamIdOk || _entries.empty()) return NO;
    NSAlert* a = [NSAlert new];
    a.alertStyle = NSAlertStyleInformational;
    a.messageText = @"Not available for Softube's own file format";
    a.informativeText = @"This is a SCMap_ file, Softube's own format. You can change values, names and so on here, but the plugin GUI, LEARN, Complete from plugin and Reset values need the VST3 plugin and cannot be used on this file.\n\nTo use them, make a new map from the VST3 version of the plugin: choose Load plugin... in the list on the left.";
    [a addButtonWithTitle:@"OK"];
    [a runModal];
    return YES;
}

- (void)showPluginGui:(id)sender {
    if (_guiWindow) { [_guiWindow makeKeyAndOrderFront:nil]; return; }
    if ([self refuseSoftubeFile]) return;
    if (![self ensureGuiPlugin]) return;
    [_window makeFirstResponder:nil];

    SCGuiHandler* h = new SCGuiHandler();
    __weak AppDelegate* ws = self;
    h->onPerform = [ws](Steinberg::Vst::ParamID pid, double v) { [ws guiParam:(unsigned long long)pid value:v]; };
    h->onEnd = [ws]() { [ws guiCommit]; };
    h->onRestart = [ws](Steinberg::int32 f) { [ws guiRestart:(int)f]; };
    h->onResize = [ws](int w, int hh) { [ws guiResizeToWidth:w height:hh]; };

    std::string err;
    GuiSession* s = guiOpenSession(std::string(_pluginPath.UTF8String), _pluginClass, h, err);
    if (!s) {
        h->alive->store(false);
        h->release();
        [self setStatusText:[NSString stringWithFormat:@"Could not show the plugin GUI: %s", err.c_str()]];
        NSAlert* a = [NSAlert new];
        a.alertStyle = NSAlertStyleWarning;
        a.messageText = @"Could not show the plugin GUI";
        a.informativeText = [NSString stringWithUTF8String:err.c_str()] ?: @"Unknown error";
        [a addButtonWithTitle:@"OK"];
        [a runModal];
        return;
    }

    Steinberg::ViewRect r{};
    if (s->view->getSize(&r) != Steinberg::kResultOk || r.right - r.left < 40 || r.bottom - r.top < 40) {
        r.left = 0; r.top = 0; r.right = 800; r.bottom = 600;
    }
    CGFloat cw = r.right - r.left, ch = r.bottom - r.top;
    const BOOL canResize = s->view->canResize() == Steinberg::kResultTrue;
    NSWindowStyleMask style = NSWindowStyleMaskTitled | NSWindowStyleMaskClosable | NSWindowStyleMaskMiniaturizable;
    if (canResize) style |= NSWindowStyleMaskResizable;
    NSWindow* w = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, cw, ch) styleMask:style
                                                 backing:NSBackingStoreBuffered defer:NO];
    w.releasedWhenClosed = NO;
    w.delegate = self;
    NSView* host = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, cw, ch)];
    w.contentView = host;
    w.title = [NSString stringWithFormat:@"%@ - plugin GUI",
               [_pluginPath.lastPathComponent stringByDeletingPathExtension]];
    _gui = s;
    _guiWindow = w;
    _guiHost = host;

    s->view->setFrame(s->handler);
    if (s->view->attached((__bridge void*)host, Steinberg::kPlatformTypeNSView) != Steinberg::kResultOk) {
        [self closeGuiClosingWindow:YES];
        [self setStatusText:@"The plugin could not attach its GUI to the window."];
        return;
    }
    s->attached = true;
    if (s->view->getSize(&r) == Steinberg::kResultOk && r.right - r.left >= 40 && r.bottom - r.top >= 40) {
        [w setContentSize:NSMakeSize(r.right - r.left, r.bottom - r.top)];
    }
    [w center];
    [w makeKeyAndOrderFront:nil];
    [self updateGuiButton];
    [self setStatusText:@"Plugin GUI opened. Change a control in it and the value in the table follows (current map)."];
}

// One button: opens the plugin GUI, or closes it when it is open
- (void)toggleGui:(id)sender {
    if (_guiWindow) {
        [self guiCommit];
        [self closeGuiClosingWindow:YES];
        [self setStatusText:@"Plugin GUI closed."];
    } else {
        [self showPluginGui:sender];
    }
}

- (void)updateGuiButton {
    _guiBtn.title = _guiWindow ? @"Close plugin GUI" : @"Open plugin GUI";
}

// Closes the GUI window and releases the plugin instance that belongs to it
- (void)closeGuiClosingWindow:(BOOL)closeWindow {
    [NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(guiCommit) object:nil];
    _guiEditPending = NO;
    [self closeLearnPanel];
    GuiSession* s = _gui;
    NSWindow* w = _guiWindow;
    _gui = nullptr;
    _guiWindow = nil;
    _guiHost = nil;
    if (w) w.delegate = nil;
    if (s) guiCloseSession(s);
    if (w && closeWindow) [w close];
    [self updateGuiButton];
}

// ---------- LEARN: pick a Console 1 control, move a control in the plugin window ----------
// The panel is a small floating window with the controls placed like on the Console 1 hardware.

- (void)toggleLearn:(id)sender {
    if (_learnPanel) { [self closeLearnPanel]; [self setStatusText:@"LEARN closed."]; return; }
    if (_entries.empty()) return;
    if ([self refuseSoftubeFile]) return;
    if (mapsToItems([self currentMapTypeIndex]).empty()) {
        [self setStatusText:@"This mapType has no controls to learn (a Pre map has no mapsTo choices)."];
        return;
    }
    if (!_guiWindow) { [self showPluginGui:nil]; if (!_guiWindow) return; }
    _learnHasPos = NO;
    _learnShift = NO;
    [self buildLearnPanel];
    [self setStatusText:@"LEARN: click a Console 1 control in the panel (it turns orange), then move the matching control in the plugin window. Values in the table are not changed while LEARN is open."];
}

- (void)learnRememberSize {
    if (_learnPanel && _learnLogicalW > 0) _learnScale = _learnPanel.contentView.frame.size.width / _learnLogicalW;
}

- (void)closeLearnPanel {
    [self learnRememberSize];
    if (_learnObserver) { [[NSNotificationCenter defaultCenter] removeObserver:_learnObserver]; _learnObserver = nil; }
    NSPanel* p = _learnPanel;
    _learnArmed = nil;
    _learnPanel = nil;
    _learnButtons = nil;
    _learnBanner = nil;
    _learnShiftBtn = nil;
    if (p) { p.delegate = nil; [p close]; }
    _learnBtn.title = @"LEARN";
    [self guiSyncValues];                                        // the controls that were moved to map them go back to the table's values
}

- (void)buildLearnPanel {
    const NSInteger type = [self currentMapTypeIndex];
    const std::vector<std::string>& items = mapsToItems(type);
    if (items.empty()) { [self closeLearnPanel]; return; }
    auto has = [&](const std::string& n) { for (const std::string& q : items) if (q == n) return true; return false; };

    struct Placed { std::string name, shift, label; double col, level; bool button; };
    std::vector<Placed> placed;
    double extra = 0;                                            // a control without a place on the grid gets a row of its own at the bottom
    for (const std::string& n : items) {
        if (n.empty()) continue;
        if (scEndsWith(n, "_Shift") && has(n.substr(0, n.size() - 6))) continue;      // reached with the Shift button of the panel
        if (n == "SHAPE_HardGate") continue;                                          // Hard Gate is Shift + Gate
        Placed pl;
        pl.name = n;
        pl.shift = has(n + "_Shift") ? n + "_Shift" : "";
        if (n == "SHAPE_Gate" && has("SHAPE_HardGate")) pl.shift = "SHAPE_HardGate";
        std::string band;
        pl.label = scLearnLabel(n, band);
        bool found = false;
        for (const SCLearnSlot& sl : kLearnSlots)
            if (n == sl.name) { pl.col = sl.col; pl.level = sl.level; pl.button = sl.button; found = true; break; }
        if (!found) { pl.col = fmod(extra, 4.0); pl.level = 4.5 + floor(extra / 4.0); pl.button = false; extra += 1; }
        placed.push_back(pl);
    }
    auto occupied = [&](int col, int row) {
        for (const Placed& pl : placed) if (!pl.button && (int)pl.col == col && (int)pl.level == row) return true;
        return false;
    };

    const CGFloat padX = 18, cellW = 92, mainH = 64, pitch = 74, headH = 84, footH = 30;
    const double lastLevel = 3.5 + (extra > 0 ? 1 + floor((extra - 1) / 4.0) : 0);
    const CGFloat pw = padX * 2 + 4 * cellW;
    const CGFloat ph = headH + (CGFloat)lastLevel * pitch + mainH + footH;

    NSPanel* pn = [[NSPanel alloc] initWithContentRect:NSMakeRect(0, 0, pw, ph)
                                             styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable | NSWindowStyleMaskResizable | NSWindowStyleMaskUtilityWindow
                                               backing:NSBackingStoreBuffered defer:NO];
    pn.releasedWhenClosed = NO;
    pn.floatingPanel = YES;
    pn.hidesOnDeactivate = NO;
    pn.becomesKeyOnlyIfNeeded = YES;
    pn.delegate = self;
    NSString* typeName = mapTypeTitles()[(NSUInteger)type];
    pn.title = [NSString stringWithFormat:@"LEARN - %@", typeName];
    // Everything is laid out in pw x ph and drawn scaled to the window, which keeps its proportions when it is resized
    NSView* host = pn.contentView;
    host.autoresizesSubviews = NO;
    SCBoxView* v = [[SCBoxView alloc] initWithFrame:NSMakeRect(0, 0, pw, ph)];
    v.autoresizesSubviews = NO;
    [host addSubview:v];
    _learnLogicalW = pw;
    pn.contentAspectRatio = NSMakeSize(pw, ph);
    pn.contentMinSize = NSMakeSize(pw * 0.6, ph * 0.6);
    if (_learnScale > 0.3) [pn setContentSize:NSMakeSize(pw * _learnScale, ph * _learnScale)];
    {
        __weak NSView* wv = v;
        __weak NSView* wh = host;
        const NSSize logical = NSMakeSize(pw, ph);
        void (^fit)(void) = ^{ NSView* a = wv; NSView* b = wh; if (!a || !b) return; a.frame = b.bounds; [a setBoundsSize:logical]; a.needsDisplay = YES; };
        fit();
        _learnObserver = [[NSNotificationCenter defaultCenter] addObserverForName:NSWindowDidResizeNotification object:pn queue:nil
                                                                        usingBlock:^(NSNotification* note) { fit(); }];
    }

    _learnBanner = [NSTextField wrappingLabelWithString:@""];
    _learnBanner.font = [NSFont systemFontOfSize:11.5 weight:NSFontWeightMedium];
    _learnBanner.frame = NSMakeRect(padX, ph - 58, pw - 2 * padX, 32);
    [v addSubview:_learnBanner];
    NSTextField* legend = [NSTextField labelWithString:@"grey = free    green = used (the id)    Option-click = clear"];
    legend.font = [NSFont systemFontOfSize:10];
    legend.textColor = [NSColor secondaryLabelColor];
    legend.frame = NSMakeRect(padX, 10, pw - 2 * padX - 74, 14);
    [v addSubview:legend];
    NSButton* doneBtn = [NSButton buttonWithTitle:@"Done" target:self action:@selector(toggleLearn:)];
    doneBtn.controlSize = NSControlSizeSmall;
    doneBtn.font = [NSFont systemFontOfSize:11];
    doneBtn.frame = NSMakeRect(pw - padX - 64, 6, 64, 22);
    [v addSubview:doneBtn];

    auto levelOf = [&](double col, double level, bool button) { return (!button && (col == 0 || col == 3)) ? level + 0.5 : level; };
    _learnButtons = [NSMutableArray array];
    __weak AppDelegate* ws = self;
    for (int col = 0; col < 4; ++col)                         // the empty places of the hardware, faint
        for (int row = 0; row < 3; ++row) {
            if (occupied(col, row)) continue;
            SCKnobView* g = [[SCKnobView alloc] initWithFrame:NSMakeRect(padX + col * cellW, ph - headH - (CGFloat)levelOf(col, row, false) * pitch - mainH, cellW, mainH)];
            g.title = @" ";
            g.state = 3;
            [v addSubview:g];
        }
    auto addKnob = [&](const std::string& nm, const std::string& shiftNm, NSString* ttl, BOOL square, CGFloat x, CGFloat y) {
        SCKnobView* k = [[SCKnobView alloc] initWithFrame:NSMakeRect(x, y, cellW, mainH)];
        k.name = [NSString stringWithUTF8String:nm.c_str()];
        k.shiftName = shiftNm.empty() ? nil : [NSString stringWithUTF8String:shiftNm.c_str()];
        k.title = ttl;
        k.square = square;
        __weak SCKnobView* wk = k;
        __weak AppDelegate* wd = ws;                              // a copy that belongs to this call, not a reference to the caller's variable
        k.onClick = ^(BOOL option) { SCKnobView* kk = wk; AppDelegate* dd = wd; if (kk && dd) [dd learnPickKnob:kk option:option]; };
        [v addSubview:k];
        [_learnButtons addObject:k];
    };
    for (const Placed& pl : placed) {
        const CGFloat x = padX + (CGFloat)pl.col * cellW;
        const CGFloat yTop = ph - headH - (CGFloat)levelOf(pl.col, pl.level, pl.button) * pitch;
        addKnob(pl.name, pl.shift, [NSString stringWithUTF8String:pl.label.c_str()], pl.button, x, yTop - mainH);
        if (type == 3 && !pl.button && pl.level == 0) {       // EQ: the band names above the columns
            std::string band;
            scLearnLabel(pl.name, band);
            NSTextField* bl = [NSTextField labelWithString:[NSString stringWithUTF8String:band.c_str()]];
            bl.font = [NSFont systemFontOfSize:12 weight:NSFontWeightSemibold];
            bl.textColor = [NSColor secondaryLabelColor];
            bl.alignment = NSTextAlignmentCenter;
            bl.frame = NSMakeRect(x, yTop + 2, cellW, 16);
            [v addSubview:bl];
        }
    }

    {   // the Shift button of the hardware: press it first, then the controls are the shift functions
        SCKnobView* sb = [[SCKnobView alloc] initWithFrame:NSMakeRect(padX + 1.5 * cellW, ph - headH - 3.5 * pitch - mainH, cellW, mainH)];
        sb.name = @"__shift";
        sb.title = @"shift";
        sb.yellow = YES;
        sb.onClick = ^(BOOL option) { [ws learnShiftToggled:nil]; };
        [v addSubview:sb];
        _learnShiftBtn = sb;
    }
    _learnPanel = pn;
    _learnBtn.title = @"LEARN (on)";
    [self updateLearnButtons];
    if (_learnHasPos) {
        [pn setFrameTopLeftPoint:_learnTopLeft];
    } else {
        const NSRect gf = _guiWindow.frame;
        const NSRect vis = (_guiWindow.screen ?: [NSScreen mainScreen]).visibleFrame;
        CGFloat x = NSMaxX(gf) + 10;
        if (x + pw > NSMaxX(vis)) x = NSMinX(gf) - pw - 10;
        if (x < NSMinX(vis)) x = NSMaxX(vis) - pw;
        [pn setFrameTopLeftPoint:NSMakePoint(x, NSMaxY(gf))];
    }
    [pn orderFront:nil];
}

// The mapType changed (another map tab): the panel shows the controls of the new type, in the same place
- (void)rebuildLearnPanelIfOpen {
    if (!_learnPanel) return;
    const NSRect f = _learnPanel.frame;
    _learnTopLeft = NSMakePoint(NSMinX(f), NSMaxY(f));
    _learnHasPos = YES;
    [self closeLearnPanel];
    if (!_entries.empty() && !mapsToItems([self currentMapTypeIndex]).empty()) [self buildLearnPanel];
}

- (void)updateLearnButtons {
    if (!_learnPanel || _entries.empty()) return;
    for (SCKnobView* k in _learnButtons) {
        NSString* act = _learnShift ? k.shiftName : k.name;               // with Shift on, the same place is the shift function
        if (!act.length) { k.idText = @""; k.state = 3; k.onClick = k.onClick; continue; }   // nothing on this place in shift mode
        const std::string nm = std::string(act.UTF8String);
        long long usedId = -1;
        bool used = false;
        for (const Param* q : allParams(_entries[_cur])) {
            if (q->mapsTo != nm) continue;
            used = true;
            usedId = (q == &_entries[_cur].fake) ? fakeThresholdId(_entries[_cur]) : q->id;
            break;
        }
        k.idText = used ? [NSString stringWithFormat:@"%lld", usedId] : @"";
        k.state = (_learnArmed && [_learnArmed isEqualToString:act]) ? 2 : (used ? 1 : 0);
    }
    _learnShiftBtn.state = _learnShift ? 2 : 0;
    _learnPanel.title = [NSString stringWithFormat:@"LEARN - %@%@", mapTypeTitles()[(NSUInteger)MAX((NSInteger)0, [self currentMapTypeIndex])], _learnShift ? @"  (shift)" : @""];
    if (_learnArmed) {
        _learnBanner.stringValue = [NSString stringWithFormat:@"Waiting: move the control for %@ in the plugin window.", _learnArmed];
        _learnBanner.textColor = scHex(0xF2A65A);
    } else {
        _learnBanner.stringValue = _learnShift ? @"Shift is on: the same places, now the shift functions. Click one, then move the matching control in the plugin window."
                                               : @"Click a control below, then move the matching control in the plugin window. Shift = the shift functions.";
        _learnBanner.textColor = [NSColor secondaryLabelColor];
    }
}

// The Shift button of the panel
- (void)learnShiftToggled:(id)sender {
    _learnShift = !_learnShift;
    _learnArmed = nil;
    [self updateLearnButtons];
    [self setStatusText:_learnShift ? @"LEARN: Shift is on - the controls are the shift functions." : @"LEARN: Shift is off."];
}

// A knob of the panel was clicked: the normal or the shift function of that place
- (void)learnPickKnob:(SCKnobView*)k option:(BOOL)option {
    NSString* act = _learnShift ? k.shiftName : k.name;
    if (!act.length) return;
    [self learnPickName:act option:option];
}

- (void)learnPickName:(NSString*)nms option:(BOOL)option {
    if (_entries.empty() || !nms.length) return;
    const std::string nm = std::string(nms.UTF8String);
    if (option) {                                                          // Option-click clears the choice
        Entry& e = _entries[_cur];
        BOOL any = NO;
        for (Param& q : e.params) if (q.mapsTo == nm) { q.mapsTo.clear(); any = YES; }
        if (e.fake.mapsTo == nm) { e.fake.mapsTo.clear(); any = YES; }
        _learnArmed = nil;
        [_table reloadData];
        [self noteChange];
        [self updateLearnButtons];
        [self setStatusText:any ? [NSString stringWithFormat:@"LEARN: %@ cleared.", nms]
                                : [NSString stringWithFormat:@"LEARN: %@ was not used.", nms]];
        return;
    }
    if (_learnArmed && [_learnArmed isEqualToString:nms]) {
        _learnArmed = nil;
        [self setStatusText:@"LEARN: nothing selected."];
    } else {
        _learnArmed = nms;
        _learnArmedAt = [NSProcessInfo processInfo].systemUptime;
        [self setStatusText:[NSString stringWithFormat:@"LEARN: %@ is orange - now move the matching control in the plugin window.", nms]];
    }
    [self updateLearnButtons];
}

// A control was moved while a Console 1 control was picked: that parameter gets the mapsTo. Returns YES when something was assigned.
- (BOOL)learnAssignParamIndex:(size_t)idx {
    if ([NSProcessInfo processInfo].systemUptime - _learnArmedAt < 0.3) return NO;     // not the plugin's own chatter right after the click
    Entry& e = _entries[_cur];
    if (idx >= visibleParamCount(e)) {
        [self setStatusText:@"LEARN: that parameter is hidden by \"last id\". Move another control."];
        return NO;
    }
    const std::string nm = std::string(_learnArmed.UTF8String);
    for (Param& q : e.params) if (q.mapsTo == nm) q.mapsTo.clear();       // a choice can only be used once: it moves here
    if (e.fake.mapsTo == nm) e.fake.mapsTo.clear();
    e.params[idx].mapsTo = nm;
    NSString* done = _learnArmed;
    _learnArmed = nil;
    [self updateLearnButtons];
    [_table reloadData];
    [self setStatusText:[NSString stringWithFormat:@"LEARN: %@ = id %lld (%s). Pick the next control.",
                         done, e.params[idx].id, e.params[idx].name.c_str()]];
    return YES;
}

// A control was moved in the plugin's window: take the value over in the table (current map)
- (void)guiParam:(unsigned long long)pid value:(double)v {
    if (_entries.empty() || !_gui || _guiSyncing) return;
    BOOL changed = NO;
    size_t foundIdx = (size_t)-1;
    std::vector<Param>& plist = _entries[_cur].params;
    for (size_t i = 0; i < plist.size(); ++i) {
        if (plist[i].missParamId || plist[i].paramId != pid) continue;
        foundIdx = i;
        if (!_learnPanel && plist[i].value != v) { plist[i].value = v; changed = YES; }     // while LEARN is open the table values are left alone
        break;
    }
    if (_learnArmed && foundIdx != (size_t)-1 && [self learnAssignParamIndex:foundIdx]) changed = YES;
    if (!changed) return;
    _guiEditPending = YES;
    _guiLastIdx = foundIdx;
    if (!_guiDirty) _guiDirty = [NSMutableIndexSet indexSet];
    [_guiDirty addIndex:foundIdx];
    if (!_guiFlushScheduled) {                                   // keep the plugin's own thread free: refresh the table a little later
        _guiFlushScheduled = YES;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.035 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            [self guiFlushUI];
        });
    }
}

// Table row (as shown, with a filter) of a parameter, or -1
- (NSInteger)viewRowForParamIndex:(NSInteger)idx {
    if (!gFilterOn) return idx;
    for (size_t k = 0; k < gRowMap.size(); ++k) if (gRowMap[k] == idx) return (NSInteger)k;
    return -1;
}

- (void)guiFlushUI {
    _guiFlushScheduled = NO;
    if (!_gui || _entries.empty()) return;
    // only the rows that changed are redrawn (plugins with very many parameters would otherwise be slowed down)
    NSMutableIndexSet* rows = [NSMutableIndexSet indexSet];
    const size_t vis = visibleParamCount(_entries[_cur]);
    [_guiDirty enumerateIndexesUsingBlock:^(NSUInteger i, BOOL* stop) {
        if (i >= vis) return;
        NSInteger r = [self viewRowForParamIndex:(NSInteger)i];
        if (r >= 0 && r < self.table.numberOfRows) [rows addIndex:(NSUInteger)r];
    }];
    [_guiDirty removeAllIndexes];
    NSInteger vc = [_table columnWithIdentifier:@"value"];
    if (rows.count > 0 && vc >= 0)
        [_table reloadDataForRowIndexes:rows columnIndexes:[NSIndexSet indexSetWithIndex:(NSUInteger)vc]];
    [self guiRevealParamIndex:_guiLastIdx];
    [NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(guiCommit) object:nil];
    [self performSelector:@selector(guiCommit) withObject:nil afterDelay:0.6];   // one undo step per movement
}

- (void)guiCommit {
    [NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(guiCommit) object:nil];
    if (!_guiEditPending) return;
    _guiEditPending = NO;
    [self noteChange];
}

// The other direction: pushes the values of the shown map to the plugin, so its GUI follows the table
// (a value typed in the table, a map tab that is selected, undo/redo)
- (void)guiSyncValues {
    if (!_gui || !_gui->controller || _entries.empty()) return;
    using namespace Steinberg::Vst;
    IEditController* ctl = _gui->controller;
    std::map<ParamID, bool> readOnly;                            // meters etc. are left alone
    const Steinberg::int32 cnt = ctl->getParameterCount();
    for (Steinberg::int32 i = 0; i < cnt; ++i) {
        ParameterInfo pi{};
        if (ctl->getParameterInfo(i, pi) == Steinberg::kResultOk && (pi.flags & ParameterInfo::kIsReadOnly)) readOnly[pi.id] = true;
    }
    _guiSyncing = YES;
    for (const Param& p : _entries[_cur].params) {
        if (p.missParamId || p.missValue) continue;
        ParamID pid = (ParamID)p.paramId;
        if (readOnly.count(pid)) continue;
        double want = MIN(1.0, MAX(0.0, p.value));
        if (fabs(ctl->getParamNormalized(pid) - want) > 1e-9) ctl->setParamNormalized(pid, want);
    }
    _guiSyncing = NO;
}

// Marks the table row of the parameter that is being moved in the plugin GUI, and scrolls to it if it is out of sight
- (void)guiRevealParamIndex:(size_t)idx {
    if (_entries.empty() || idx == (size_t)-1) return;
    if (idx >= visibleParamCount(_entries[_cur])) return;       // not in the table (above the id limit)
    if (_table.editedRow >= 0) return;                           // do not disturb a cell that is being typed in
    NSInteger row = (NSInteger)idx;
    if (gFilterOn) {                                             // with a filter the row may have another place - or be hidden
        row = -1;
        for (size_t k = 0; k < gRowMap.size(); ++k) if (gRowMap[k] == (NSInteger)idx) { row = (NSInteger)k; break; }
    }
    if (row < 0 || row >= _table.numberOfRows) return;
    if (_table.selectedRow != row)
        [_table selectRowIndexes:[NSIndexSet indexSetWithIndex:(NSUInteger)row] byExtendingSelection:NO];
    if (!NSContainsRect(_table.visibleRect, [_table rectOfRow:row])) [_table scrollRowToVisible:row];
}

// The plugin says that its values changed as a whole (a preset was loaded in the GUI, for instance)
- (void)guiRestart:(int)flags {
    if (!_gui || !_gui->controller || _entries.empty()) return;
    if (!(flags & Steinberg::Vst::kParamValuesChanged)) return;
    if (_learnPanel) return;                                     // LEARN only maps: the table values stay
    BOOL changed = NO;
    for (Param& p : _entries[_cur].params) {
        if (p.missParamId) continue;
        double v = _gui->controller->getParamNormalized((Steinberg::Vst::ParamID)p.paramId);
        if (v != p.value) { p.value = v; p.missValue = false; changed = YES; }
    }
    if (!changed) return;
    _guiEditPending = YES;
    [_table reloadData];
    [self guiCommit];
}

// The plugin asks for another window size
- (void)guiResizeToWidth:(int)w height:(int)h {
    if (!_guiWindow || _guiInResize || w < 20 || h < 20) return;
    _guiInResize = YES;
    [_guiWindow setContentSize:NSMakeSize(w, h)];
    if (_gui && _gui->view) {
        Steinberg::ViewRect rc{};
        rc.left = 0; rc.top = 0; rc.right = w; rc.bottom = h;
        _gui->view->onSize(&rc);
    }
    _guiInResize = NO;
}

- (void)windowDidResize:(NSNotification*)n {
    if (n.object != _guiWindow || !_gui || !_gui->view || _guiInResize) return;
    NSSize sz = [_guiWindow contentRectForFrameRect:_guiWindow.frame].size;
    Steinberg::ViewRect rc{};
    rc.left = 0; rc.top = 0; rc.right = (Steinberg::int32)sz.width; rc.bottom = (Steinberg::int32)sz.height;
    _guiInResize = YES;
    _gui->view->checkSizeConstraint(&rc);
    _gui->view->onSize(&rc);
    _guiInResize = NO;
}

- (void)windowWillClose:(NSNotification*)n {
    if (_learnPanel && n.object == _learnPanel) {              // the panel's own close button
        [self learnRememberSize];
        if (_learnObserver) { [[NSNotificationCenter defaultCenter] removeObserver:_learnObserver]; _learnObserver = nil; }
        _learnArmed = nil; _learnPanel.delegate = nil; _learnPanel = nil; _learnButtons = nil; _learnBanner = nil; _learnShiftBtn = nil;
        _learnBtn.title = @"LEARN";
        return;
    }
    if (n.object != _guiWindow) return;
    [self guiCommit];
    [self closeGuiClosingWindow:NO];
}

- (void)applicationWillTerminate:(NSNotification*)n {
    [self closeGuiClosingWindow:YES];
}

// ---------- Drag a value with the mouse ----------

- (BOOL)cellIsInvalidAtRow:(NSInteger)row column:(NSInteger)col {
    if (_entries.empty() || col < 0 || col >= (NSInteger)self.table.tableColumns.count) return NO;
    NSString* ident = self.table.tableColumns[(NSUInteger)col].identifier;
    const NSInteger rr = [self realRow:row];
    Param* pp = paramAtRow(_entries[_cur], rr);
    if (!pp || isFakeRow(_entries[_cur], rr)) return NO;
    if ([ident isEqualToString:@"setValueForDisplay"]) return setValueForDisplayInvalid(pp->setValueForDisplay);
    if ([ident isEqualToString:@"id"]) return pp->missId || (pp->missParamId && !_noParamIdOk);     // (paramId has no column: it is shown on the id cell)
    if ([ident isEqualToString:@"name"]) return pp->missName;
    if ([ident isEqualToString:@"value"]) return pp->missValue;
    return NO;
}

- (BOOL)dragCanStartRow:(NSInteger)row column:(NSInteger)col {
    if (_entries.empty() || col < 0 || col >= (NSInteger)_table.tableColumns.count) return NO;
    if (![_table.tableColumns[(NSUInteger)col].identifier isEqualToString:@"value"]) return NO;
    return paramAtRow(_entries[_cur], [self realRow:row]) != nullptr;
}

- (void)dragBeginRow:(NSInteger)row {
    _dragViewRow = row;
    _dragRow = [self realRow:row];
    _dragChanged = NO;
}

- (void)dragMoveBy:(double)delta {
    if (_entries.empty()) return;
    Param* p = paramAtRow(_entries[_cur], _dragRow);
    if (!p) return;
    double nv = MIN(1.0, MAX(0.0, p->value + delta));            // a value is always between 0 and 1 (minValue/maxValue are not used as limits)
    nv = round(nv * 1e6) / 1e6;
    if (nv == p->value) return;
    p->value = nv;
    p->missValue = false;
    _dragChanged = YES;
    [self guiSyncValues];                                        // the plugin GUI follows while dragging
    NSInteger vc = [_table columnWithIdentifier:@"value"];
    if (vc >= 0)
        [_table reloadDataForRowIndexes:[NSIndexSet indexSetWithIndex:(NSUInteger)_dragViewRow]
                          columnIndexes:[NSIndexSet indexSetWithIndex:(NSUInteger)vc]];
}

- (void)dragEnd {
    if (!_dragChanged) return;
    _dragChanged = NO;
    [self noteChange];                                           // the whole drag is one undo step
}

// A click without dragging: start typing in the cell, as before
- (void)beginEditingViewRow:(NSInteger)row column:(NSInteger)colIdx {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self->_entries.empty() || colIdx < 0 || colIdx >= (NSInteger)self.table.tableColumns.count) return;
        if (!paramAtRow(self->_entries[self->_cur], [self realRow:row])) return;
        if (self.table.editedRow == row && self.table.editedColumn == colIdx) return;
        self.startEditNow = YES;
        NSTableColumn* tc = self.table.tableColumns[(NSUInteger)colIdx];
        if (![self tableView:self.table shouldEditTableColumn:tc row:row]) { self.startEditNow = NO; return; }
        [self.table reloadDataForRowIndexes:[NSIndexSet indexSetWithIndex:(NSUInteger)row]
                              columnIndexes:[NSIndexSet indexSetWithIndex:(NSUInteger)colIdx]];
        [self.table editColumn:colIdx row:row withEvent:nil select:YES];
        self.startEditNow = NO;
    });
}

// ---------- Filter ----------

// Esc while typing in the search field: clear it and show all rows
- (BOOL)control:(NSControl*)control textView:(NSTextView*)tv doCommandBySelector:(SEL)sel {
    if (control == _filterField && sel == @selector(cancelOperation:)) {
        [tv setString:@""];
        _filterField.stringValue = @"";
        [self filterChanged:nil];
        [self setStatusText:@"Filter cleared."];
        [_window makeFirstResponder:_table];
        return YES;
    }
    return NO;
}

// Cmd+F: jump to the search field
- (void)focusFilter:(id)sender {
    [_window makeKeyAndOrderFront:nil];
    [_window makeFirstResponder:_filterField];
    [_filterField selectText:nil];
}

// Esc anywhere in the window: clear the search and show all rows again
- (void)cancelOperation:(id)sender {
    if (_filterField.stringValue.length == 0) return;
    _filterField.stringValue = @"";
    [self filterChanged:nil];
    [self setStatusText:@"Filter cleared."];
    [_window makeFirstResponder:_table];
}

- (NSInteger)realRow:(NSInteger)row {
    if (!gFilterOn) return row;
    if (row < 0 || row >= (NSInteger)gRowMap.size()) return -1;
    return gRowMap[(size_t)row];
}

// Number of rows in the parameter table (rebuilds the filter map)
- (NSInteger)filteredRowCount {
    gRowMap.clear();
    gFilterOn = NO;
    if (_entries.empty()) return 0;
    Entry& e = _entries[_cur];
    const NSInteger total = (NSInteger)visibleParamCount(e) + (e.fakeThreshold ? 1 : 0);
    NSString* f = [_filterField.stringValue stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (f.length == 0) return total;
    gFilterOn = YES;
    for (NSInteger r = 0; r < total; ++r) {
        const Param* p = paramAtRow(e, r);
        if (!p) continue;
        NSString* hay = [NSString stringWithFormat:@"%lld %@ %@ %@",
            isFakeRow(e, r) ? fakeThresholdId(e) : p->id,
            [NSString stringWithUTF8String:p->name.c_str()] ?: @"",
            [NSString stringWithUTF8String:p->displayName.c_str()] ?: @"",
            [NSString stringWithUTF8String:p->mapsTo.c_str()] ?: @""];
        if ([hay localizedCaseInsensitiveContainsString:f]) gRowMap.push_back(r);
    }
    return (NSInteger)gRowMap.size();
}

- (void)filterChanged:(id)sender {
    [_table reloadData];
    if (_entries.empty()) return;
    NSInteger shown = [self filteredRowCount];
    NSInteger total = (NSInteger)visibleParamCount(_entries[_cur]) + (_entries[_cur].fakeThreshold ? 1 : 0);
    if (gFilterOn) [self setStatusText:[NSString stringWithFormat:@"Filter: showing %ld of %ld parameters. Clear the search field to see all.", (long)shown, (long)total]];
}

- (BOOL)metersEditable {
    return !_entries.empty() && !meterMapsToValue(_entries[_cur]).empty();
}

- (void)refreshMeters {
    BOOL has = !_entries.empty();
    BOOL ed = [self metersEditable];
    size_t n = has ? _entries[_cur].meters.size() : 0;
    _meterLabel.stringValue = ed ? [NSString stringWithFormat:@"meters (%zu)", n]
                                 : [NSString stringWithFormat:@"meters (%zu) - locked (Comp/Shape only)", n];
    _meterAddBtn.enabled = ed;
    _meterDelBtn.enabled = ed;
    [_meterTable reloadData];
}

- (void)addMeter:(id)sender {
    if (![self metersEditable]) return;
    std::vector<Meter>& ms = _entries[_cur].meters;
    long long nid = 0;
    for (const Meter& m : ms) if (m.id >= nid) nid = m.id + 1;
    Meter m; m.id = nid; m.name = "Meter";
    ms.push_back(m);
    [self refreshMeters];
    NSInteger r = (NSInteger)ms.size() - 1;
    [_meterTable selectRowIndexes:[NSIndexSet indexSetWithIndex:(NSUInteger)r] byExtendingSelection:NO];
    [_meterTable scrollRowToVisible:r];
    [self noteChange];
}

- (void)deleteMeter:(id)sender {
    if (![self metersEditable]) return;
    NSInteger r = _meterTable.selectedRow;
    std::vector<Meter>& ms = _entries[_cur].meters;
    if (r < 0 || r >= (NSInteger)ms.size()) { [self setStatusText:@"Select a meter in the list first, then click Delete meter."]; return; }
    ms.erase(ms.begin() + r);
    [self refreshMeters];
    [self noteChange];
}

// Reads the plugin's own default values (for the orange values). A plugin that is not installed gives no colours.
- (void)refreshDefaults {
    _defPid.clear(); _defId.clear(); _defPluginId.clear();
    if (_entries.empty()) return;
    Entry pe;
    bool ok = false;
    if (_hasPluginDefaults) { pe = _pluginDefaults; ok = true; }
    else {
        const Entry& e = _entries[0];
        int idx = -1;
        NSString* found = findPluginByName(e.pluginName, e.pluginId, idx);
        std::string err;
        if (found && idx >= 0 && loadPlugin(found, idx, pe, err)) ok = true;
    }
    if (!ok) return;
    for (const Param& pp : pe.params) { _defPid[pp.paramId] = pp.value; _defId[pp.id] = pp.value; }
    _defPluginId = pe.pluginId;
}

// YES when the value in this row is not the plugin's own default value.
- (BOOL)valueDiffersFromDefaultAtRow:(NSInteger)row {
    if (_entries.empty() || _defPluginId.empty()) return NO;
    Entry& e = _entries[_cur];
    if (e.pluginId != _defPluginId) return NO;
    const NSInteger rr = [self realRow:row];
    const Param* p = paramAtRow(e, rr);
    if (!p || isFakeRow(e, rr) || p->missValue) return NO;
    double d = 0;
    if (!p->missParamId) { auto it = _defPid.find(p->paramId); if (it == _defPid.end()) return NO; d = it->second; }
    else if (!p->missId) { auto it = _defId.find(p->id); if (it == _defId.end()) return NO; d = it->second; }
    else return NO;
    return fabs(p->value - d) > 0.0000015;          // the file keeps 6 decimals
}

- (void)tableView:(NSTableView*)tv willDisplayCell:(id)cell forTableColumn:(NSTableColumn*)col row:(NSInteger)row {
    if (tv != _meterTable) {
        if ([col.identifier isEqualToString:@"value"] && [cell isKindOfClass:[NSTextFieldCell class]])
            ((NSTextFieldCell*)cell).textColor = [self valueDiffersFromDefaultAtRow:row] ? scHex(0xF2A65A) : [NSColor controlTextColor];
        if ([col.identifier isEqualToString:@"displayName"] && [cell isKindOfClass:[NSTextFieldCell class]]) {
            NSTextFieldCell* tc = (NSTextFieldCell*)cell;
            BOOL longName = NO;
            const NSInteger rr = [self realRow:row];
            if (!_entries.empty() && paramAtRow(_entries[_cur], rr) && !isFakeRow(_entries[_cur], rr)) {
                NSString* dn = [NSString stringWithUTF8String:paramAtRow(_entries[_cur], rr)->displayName.c_str()];
                longName = dn && charCount(dn) > kMaxDisplayNameChars;
            }
            tc.drawsBackground = longName;
            tc.backgroundColor = [[NSColor systemYellowColor] colorWithAlphaComponent:0.35];
        }
        if ([col.identifier isEqualToString:@"setValueForDisplay"] && [cell isKindOfClass:[NSPopUpButtonCell class]]) {
            NSPopUpButtonCell* pc = (NSPopUpButtonCell*)cell;
            const NSInteger rr = [self realRow:row];
            const Param* pp = (!_entries.empty() && paramAtRow(_entries[_cur], rr) && !isFakeRow(_entries[_cur], rr)) ? paramAtRow(_entries[_cur], rr) : nullptr;
            const BOOL bad = pp && setValueForDisplayInvalid(pp->setValueForDisplay);
            while (pc.numberOfItems > 4) [pc removeItemAtIndex:4];
            bool standard = !pp || pp->setValueForDisplay.empty();
            for (NSInteger k = 0; pp && k < kSetValueForDisplayCount; ++k) if (pp->setValueForDisplay == kSetValueForDisplayValues[k]) standard = true;
            if (!standard) {                                        // an own value (or a wrong one) is shown as an extra item
                [pc addItemWithTitle:[NSString stringWithFormat:bad ? @"%s  (not valid)" : @"%s", pp->setValueForDisplay.c_str()]];
                [pc selectItemAtIndex:4];
            }
            pc.bordered = !bad;
        }
        return;
    }
    BOOL ed = [self metersEditable];
    if ([cell respondsToSelector:@selector(setEnabled:)]) [cell setEnabled:ed];
    if ([cell respondsToSelector:@selector(setTextColor:)])
        [cell setTextColor:ed ? [NSColor controlTextColor] : [NSColor disabledControlTextColor]];
}

// ---------- Table ----------

- (NSInteger)numberOfRowsInTableView:(NSTableView*)tv {
    if (tv == _meterTable) return _entries.empty() ? 0 : (NSInteger)_entries[_cur].meters.size();
    return [self filteredRowCount];
}

// ---------- mapsTo ----------

- (NSInteger)currentMapTypeIndex {
    if (_entries.empty()) return -1;
    for (NSInteger i = 0; i < kMapTypeCount; ++i)
        if (_entries[_cur].mapType == kMapTypes[i]) return i;
    return -1;
}

// Blank item first, then the choices for the selected mapType (gaps between the groups)
- (void)rebuildMapsToMenu {
    NSInteger t = [self currentMapTypeIndex];
    if (t == _mapsToCellType) return;
    _mapsToCellType = t;
    if (_learnPanel) dispatch_async(dispatch_get_main_queue(), ^{ [self rebuildLearnPanelIfOpen]; });
    NSMenu* m = _mapsToCell.menu;
    m.autoenablesItems = NO;
    [m removeAllItems];
    [m addItemWithTitle:@"" action:nil keyEquivalent:@""];
    for (const std::string& nm : mapsToItems(t)) {
        if (nm.empty()) {
            [m addItem:[NSMenuItem separatorItem]];
        } else {
            NSString* title = [NSString stringWithUTF8String:nm.c_str()];
            [m addItemWithTitle:(title ? title : @"") action:nil keyEquivalent:@""];
        }
    }
}

// Choices that are already used by another id are struck through
- (void)refreshMapsToStrikesForRow:(NSInteger)row {
    std::map<std::string, long long> used;
    const Param* thisRow = paramAtRow(_entries[_cur], row);
    for (const Param* q : allParams(_entries[_cur]))
        if (q != thisRow && !q->mapsTo.empty()) used[q->mapsTo] = (q == &_entries[_cur].fake) ? fakeThresholdId(_entries[_cur]) : q->id;

    NSFont* f = [NSFont systemFontOfSize:[NSFont smallSystemFontSize]];
    NSDictionary* struck = @{ NSFontAttributeName: f,
                              NSStrikethroughStyleAttributeName: @(NSUnderlineStyleSingle),
                              NSForegroundColorAttributeName: [NSColor disabledControlTextColor] };
    NSMenu* m = _mapsToCell.menu;
    for (NSInteger k = 1; k < m.numberOfItems; ++k) {
        NSMenuItem* it = [m itemAtIndex:k];
        if (it.isSeparatorItem) continue;
        BOOL isUsed = used.count(toStd(it.title)) > 0;
        it.attributedTitle = isUsed ? [[NSAttributedString alloc] initWithString:it.title attributes:struck] : nil;
    }
}

// One click anywhere in a text cell starts editing it (not only a click on the text itself)
- (void)tableClicked:(id)sender {
    NSInteger row = _table.clickedRow, colIdx = _table.clickedColumn;
    if (row < 0 || colIdx < 0 || colIdx >= (NSInteger)_table.tableColumns.count) return;
    NSString* ident = _table.tableColumns[(NSUInteger)colIdx].identifier;
    if (!([ident isEqualToString:@"displayName"] || [ident isEqualToString:@"value"] ||
          [ident isEqualToString:@"minValue"] || [ident isEqualToString:@"maxValue"] || [ident isEqualToString:@"guiQuantization"])) return;
    dispatch_async(dispatch_get_main_queue(), ^{      // after a reload from a previous edit
        if (self->_entries.empty() || !paramAtRow(self->_entries[self->_cur], [self realRow:row])) return;
        if (self.table.editedRow == row && self.table.editedColumn == colIdx) return;   // already editing it
        self.startEditNow = YES;
        // SUGGEST_FIX: editColumn:row: does not ask the delegate, so run the displayName suggestion here
        NSTableColumn* tc = self.table.tableColumns[(NSUInteger)colIdx];
        if (![self tableView:self.table shouldEditTableColumn:tc row:row]) { self.startEditNow = NO; return; }
        [self.table reloadDataForRowIndexes:[NSIndexSet indexSetWithIndex:(NSUInteger)row]
                              columnIndexes:[NSIndexSet indexSetWithIndex:(NSUInteger)colIdx]];
        [self.table editColumn:colIdx row:row withEvent:nil select:YES];
        self.startEditNow = NO;
    });
}

- (BOOL)tableView:(NSTableView*)tv shouldEditTableColumn:(NSTableColumn*)col row:(NSInteger)row {
    if (tv == _meterTable)
        return [self metersEditable] && ([col.identifier isEqualToString:@"mCheck"] || [col.identifier isEqualToString:@"mName"]);
    NSString* colId = col.identifier;
    row = [self realRow:row];
    if (!_entries.empty() && isFakeRow(_entries[_cur], row) &&      // FakeThreshold row: only value/minValue/maxValue can be changed
        !([colId isEqualToString:@"mapsTo"] || [colId isEqualToString:@"value"] || [colId isEqualToString:@"minValue"] || [colId isEqualToString:@"maxValue"]))
        return NO;
    BOOL typedCol = [colId isEqualToString:@"displayName"] || [colId isEqualToString:@"value"] ||
                    [colId isEqualToString:@"minValue"] || [colId isEqualToString:@"maxValue"] ||
                    [colId isEqualToString:@"guiQuantization"];
    if (!typedCol) return col.isEditable;                 // dropdown columns etc.: as before
    if (!_startEditNow) {
        NSEvent* ev = NSApp.currentEvent;                 // keyboard (Return/Tab) may start editing, a mouse click is handled by tableClicked:
        if (!(ev && ev.type == NSEventTypeKeyDown)) return NO;
    }
    if (![colId isEqualToString:@"displayName"]) return YES;
    if (_entries.empty() || !paramAtRow(_entries[_cur], row)) return NO;

    std::vector<Param>& ps = _entries[_cur].params;
    if (ps[(size_t)row].displayName.empty()) {
        NSCharacterSet* ws = [NSCharacterSet whitespaceAndNewlineCharacterSet];
        NSString* nm = [[NSString stringWithUTF8String:ps[(size_t)row].name.c_str()] stringByTrimmingCharactersInSet:ws];
        NSString* suggestion = nm ? [firstChars(nm, kMaxDisplayNameChars) stringByTrimmingCharactersInSet:ws] : @"";
        if (suggestion.length > 0) ps[(size_t)row].displayName = toStd(suggestion);
    }
    return YES;
}

- (NSCell*)tableView:(NSTableView*)tv dataCellForTableColumn:(NSTableColumn*)col row:(NSInteger)row {
    if (!col) return nil;
    if ([col.identifier isEqualToString:@"mapsTo"] && !_entries.empty()) {
        [self rebuildMapsToMenu];
        [self refreshMapsToStrikesForRow:[self realRow:row]];
        return _mapsToCell;
    }
    return [col dataCellForRow:row];
}

- (id)tableView:(NSTableView*)tv objectValueForTableColumn:(NSTableColumn*)col row:(NSInteger)row {
    if (tv == _meterTable) {
        if (_entries.empty() || row < 0 || row >= (NSInteger)_entries[_cur].meters.size()) return @"";
        const Meter& m = _entries[_cur].meters[(size_t)row];
        if ([col.identifier isEqualToString:@"mCheck"]) return @(m.useMapsTo ? 1 : 0);
        if ([col.identifier isEqualToString:@"mId"]) return [NSString stringWithFormat:@"%lld", m.id];
        return [NSString stringWithUTF8String:m.name.c_str()] ?: @"";
    }
    row = [self realRow:row];
    if (_entries.empty() || !paramAtRow(_entries[_cur], row)) return @"";
    const Param& p = *paramAtRow(_entries[_cur], row);
    NSString* ident = col.identifier;
    if ([ident isEqualToString:@"id"]) {
        if (p.missId && !isFakeRow(_entries[_cur], row)) return @"";
        return [NSString stringWithFormat:@"%lld", isFakeRow(_entries[_cur], row) ? fakeThresholdId(_entries[_cur]) : p.id];
    }
    if ([ident isEqualToString:@"name"]) {
        if (p.missName) return @"";
        NSString* s = [NSString stringWithUTF8String:p.name.c_str()];
        return s ? s : @"";
    }
    if ([ident isEqualToString:@"mapsTo"]) {
        if (p.mapsTo.empty()) return @0;
        const std::vector<std::string>& items = mapsToItems([self currentMapTypeIndex]);
        for (size_t k = 0; k < items.size(); ++k)
            if (items[k] == p.mapsTo) return @((NSInteger)k + 1);
        return @0;   // not in the list (kept in the file until the user changes it)
    }
    if ([ident isEqualToString:@"displayName"]) {
        NSString* s = [NSString stringWithUTF8String:p.displayName.c_str()];
        return s ? s : @"";
    }
    if ([ident isEqualToString:@"paramType"]) {
        if (isFakeRow(_entries[_cur], row)) return @"";
        auto it = gParamType.find(p.paramId);
        NSString* t = it == gParamType.end() ? nil : [NSString stringWithUTF8String:it->second.c_str()];
        return t ? t : @"";
    }
    if ([ident isEqualToString:@"minValue"]) return p.hasMin ? [NSString stringWithUTF8String:num(p.minValue).c_str()] : @"";
    if ([ident isEqualToString:@"maxValue"]) return p.hasMax ? [NSString stringWithUTF8String:num(p.maxValue).c_str()] : @"";
    if ([ident isEqualToString:@"guiQuantization"]) return p.guiQuantization > 0 ? [NSString stringWithFormat:@"%d", p.guiQuantization] : @"";
    if ([ident isEqualToString:@"setValueForDisplay"]) {
        for (NSInteger i = 0; i < kSetValueForDisplayCount; ++i)
            if (p.setValueForDisplay == kSetValueForDisplayValues[i]) return @(i + 1);
        return p.setValueForDisplay.empty() ? @0 : @(kSetValueForDisplayCount + 2);   // blank, or the extra item with an own / wrong value
    }
    if ([ident isEqualToString:@"knobMode"]) {
        for (NSInteger i = 0; i < kKnobModeCount; ++i)
            if (p.knobMode == kKnobModes[i]) return @(i + 1);
        return @0;   // blank (also used for an unknown mode in a loaded file, which is kept until changed)
    }
    if (p.missValue) return @"";
    return [NSString stringWithUTF8String:num(p.value).c_str()];
}

- (void)tableView:(NSTableView*)tv setObjectValue:(id)obj forTableColumn:(NSTableColumn*)col row:(NSInteger)row {
    if (tv == _meterTable) {
        if (![self metersEditable] || row < 0 || row >= (NSInteger)_entries[_cur].meters.size()) return;
        std::vector<Meter>& ms = _entries[_cur].meters;
        if ([col.identifier isEqualToString:@"mCheck"]) {
            BOOL on = [obj respondsToSelector:@selector(boolValue)] ? [obj boolValue] : NO;
            for (Meter& m : ms) m.useMapsTo = false;           // only one meter per map
            if (on) ms[(size_t)row].useMapsTo = true;
        } else if ([col.identifier isEqualToString:@"mName"]) {
            NSString* t = [obj isKindOfClass:[NSString class]]
                ? [(NSString*)obj stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]] : @"";
            if (t.length == 0) { dispatch_async(dispatch_get_main_queue(), ^{ [self.meterTable reloadData]; }); return; }
            ms[(size_t)row].name = toStd(t);
        }
        [_meterTable reloadData];
        [self noteChange];
        return;
    }
    [self setValueImpl:obj forColumn:col row:row];
    [self guiSyncValues];
    [self noteChange];
}

- (void)setValueImpl:(id)obj forColumn:(NSTableColumn*)col row:(NSInteger)row {
    row = [self realRow:row];
    if (_entries.empty() || !paramAtRow(_entries[_cur], row)) return;
    NSString* ident = col.identifier;
    if (isFakeRow(_entries[_cur], row) &&
        !([ident isEqualToString:@"mapsTo"] || [ident isEqualToString:@"value"] || [ident isEqualToString:@"minValue"] || [ident isEqualToString:@"maxValue"])) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self.table reloadData]; });
        return;
    }

    if ([ident isEqualToString:@"mapsTo"]) {
        NSInteger idx = [obj respondsToSelector:@selector(integerValue)] ? [obj integerValue] : 0;
        const std::vector<std::string>& items = mapsToItems([self currentMapTypeIndex]);
        Param& pp = *paramAtRow(_entries[_cur], row);
        if (idx <= 0 || idx > (NSInteger)items.size()) {
            pp.mapsTo.clear();                                  // blank = no choice
        } else {
            const std::string nm = items[(size_t)idx - 1];
            if (nm.empty()) { dispatch_async(dispatch_get_main_queue(), ^{ [self.table reloadData]; }); return; }
            for (const Param* q : allParams(_entries[_cur])) {
                if (q == &pp || q->mapsTo != nm) continue;
                const BOOL qFake = (q == &_entries[_cur].fake);
                const long long qid = qFake ? fakeThresholdId(_entries[_cur]) : q->id;
                NSString* msg = [NSString stringWithFormat:
                    @"\"%s\" has already been selected for id %lld.\n\n"
                    @"Each mapsTo choice can only be used once. Choose another one, or clear it at id %lld first.",
                    nm.c_str(), qid, qid];
                if (!qFake && (size_t)(q - &_entries[_cur].params[0]) >= visibleParamCount(_entries[_cur]))
                    msg = [msg stringByAppendingString:@"\n\nThat id is currently hidden by \"last id\"."];
                dispatch_async(dispatch_get_main_queue(), ^{
                    NSAlert* a = [NSAlert new];
                    a.alertStyle = NSAlertStyleWarning;
                    a.messageText = @"Already selected";
                    a.informativeText = msg;
                    [a addButtonWithTitle:@"OK"];
                    [a runModal];
                    [self.table reloadData];
                });
                return;
            }
            pp.mapsTo = nm;
        }
        dispatch_async(dispatch_get_main_queue(), ^{ [self.table reloadData]; });
        return;
    }

    if ([ident isEqualToString:@"guiQuantization"]) {
        NSString* text = [obj isKindOfClass:[NSString class]] ? (NSString*)obj : [obj description];
        NSString* trimmed = [text stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        Param& pp = _entries[_cur].params[(size_t)row];
        if (trimmed.length == 0) {                       // empty = not set (the line is left out of the file)
            pp.guiQuantization = 0;
        } else {
            std::string raw = toStd(trimmed);
            int gv = 0;
            if (!jsValidGuiQ(raw, gv)) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    [self showInvalidGuiQuantizationWarning:text];
                    [self.table reloadData];
                });
                return;
            }
            pp.guiQuantization = gv;
        }
        dispatch_async(dispatch_get_main_queue(), ^{ [self.table reloadData]; });
        return;
    }

    if ([ident isEqualToString:@"setValueForDisplay"]) {
        NSInteger idx = [obj respondsToSelector:@selector(integerValue)] ? [obj integerValue] : 0;
        if (idx == kSetValueForDisplayCount + 1) {               // "Enter own value...": ask for a number from 0.0 to 1.0
            const NSInteger curMap = _cur;
            const size_t prow = (size_t)row;
            dispatch_async(dispatch_get_main_queue(), ^{
                if (curMap >= 0 && (size_t)curMap < self->_entries.size() && prow < self->_entries[(size_t)curMap].params.size()) {
                    const std::string cur = self->_entries[(size_t)curMap].params[prow].setValueForDisplay;
                    NSString* initial = (!cur.empty() && !setValueForDisplayInvalid(cur)) ? [NSString stringWithUTF8String:cur.c_str()] : @"0.5";
                    NSString* res = [self askSetValueForDisplay:initial];
                    if (res) {
                        self->_entries[(size_t)curMap].params[prow].setValueForDisplay = toStd(res);
                        [self noteChange];
                    }
                }
                [self.table reloadData];
            });
            return;
        }
        if (idx > kSetValueForDisplayCount + 1) {                // the extra item (own or wrong value) was chosen again: nothing changes
            dispatch_async(dispatch_get_main_queue(), ^{ [self.table reloadData]; });
            return;
        }
        _entries[_cur].params[(size_t)row].setValueForDisplay =
            (idx >= 1 && idx <= kSetValueForDisplayCount) ? kSetValueForDisplayValues[idx - 1] : "";
        dispatch_async(dispatch_get_main_queue(), ^{ [self.table reloadData]; });
        return;
    }

    if ([ident isEqualToString:@"knobMode"]) {
        NSInteger idx = [obj respondsToSelector:@selector(integerValue)] ? [obj integerValue] : 0;
        _entries[_cur].params[(size_t)row].knobMode = (idx >= 1 && idx <= kKnobModeCount) ? kKnobModes[idx - 1] : "";
        dispatch_async(dispatch_get_main_queue(), ^{ [self.table reloadData]; });
        return;
    }

    if ([ident isEqualToString:@"displayName"]) {
        NSString* t = [obj isKindOfClass:[NSString class]] ? (NSString*)obj : @"";
        t = [t stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        _entries[_cur].params[(size_t)row].displayName = toStd(t);   // empty = the line is left out of the file
        if (charCount(t) > kMaxDisplayNameChars) {
            const NSInteger curMap = _cur;
            const size_t prow = (size_t)row;
            NSString* full = t;
            dispatch_async(dispatch_get_main_queue(), ^{
                if ([self askLongDisplayName:full] && curMap >= 0 && (size_t)curMap < self->_entries.size() &&
                    prow < self->_entries[(size_t)curMap].params.size()) {
                    NSString* cut = [firstChars(full, kMaxDisplayNameChars) stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
                    self->_entries[(size_t)curMap].params[prow].displayName = toStd(cut);
                    [self noteChange];
                }
                [self.table reloadData];
            });
            return;
        }
        dispatch_async(dispatch_get_main_queue(), ^{ [self.table reloadData]; });
        return;
    }

    if ([ident isEqualToString:@"minValue"] || [ident isEqualToString:@"maxValue"]) {
        BOOL isMin = [ident isEqualToString:@"minValue"];
        NSString* text = [obj isKindOfClass:[NSString class]] ? (NSString*)obj : [obj description];
        NSString* trimmed = [text stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        Param& pp = *paramAtRow(_entries[_cur], row);
        if (trimmed.length == 0) {                       // empty = not set (FakeThreshold: back to 0 / 1)
            if (isFakeRow(_entries[_cur], row)) { if (isMin) { pp.minValue = 0; pp.hasMin = true; } else { pp.maxValue = 1; pp.hasMax = true; } }
            else if (isMin) pp.hasMin = false; else pp.hasMax = false;
        } else {
            double mv = 0;
            if (!parseValue(trimmed, mv)) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    [self showInvalidValueWarning:text];
                    [self.table reloadData];
                });
                return;
            }
            if (isMin) { pp.minValue = mv; pp.hasMin = true; } else { pp.maxValue = mv; pp.hasMax = true; }
        }
        dispatch_async(dispatch_get_main_queue(), ^{ [self.table reloadData]; });
        return;
    }

    if (![ident isEqualToString:@"value"]) return;
    NSString* text = [obj isKindOfClass:[NSString class]] ? (NSString*)obj : [obj description];
    double v = 0;
    if (!parseValue(text, v)) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self showInvalidValueWarning:text];
            [self.table reloadData];
        });
        return;
    }
    paramAtRow(_entries[_cur], row)->value = v;
    paramAtRow(_entries[_cur], row)->missValue = false;
    dispatch_async(dispatch_get_main_queue(), ^{ [self.table reloadData]; });
}

// A displayName longer than kMaxDisplayNameChars is allowed, but Console 1 cuts it off. Returns YES when the user wants it shortened.
- (BOOL)askLongDisplayName:(NSString*)full {
    NSString* kept = firstChars(full, kMaxDisplayNameChars);
    NSAlert* a = [NSAlert new];
    a.alertStyle = NSAlertStyleWarning;
    a.messageText = @"This displayName is longer than Console 1 can show";
    a.informativeText = [NSString stringWithFormat:
        @"\"%@\" has %lu characters, which is more than Console 1 can show. It will look like this:\n\n\"%@..\"\n\n"
        @"You can keep the full name (it is saved as you typed it) or shorten it to %lu characters.",
        full, (unsigned long)charCount(full), kept, (unsigned long)kMaxDisplayNameChars];
    [a addButtonWithTitle:@"Keep full name"];
    [a addButtonWithTitle:[NSString stringWithFormat:@"Shorten to %lu", (unsigned long)kMaxDisplayNameChars]];
    return [a runModal] == NSAlertSecondButtonReturn;
}

- (void)showInvalidGuiQuantizationWarning:(NSString*)text {
    NSAlert* a = [NSAlert new];
    a.alertStyle = NSAlertStyleWarning;
    a.messageText = @"Invalid guiQuantization";
    a.informativeText = [NSString stringWithFormat:
        @"\"%@\" is not allowed.\n\n"
        @"guiQuantization must be a whole number from 2 to 15 (no decimals, letters or negative numbers).\n"
        @"Leave the field empty if you do not want the line in the file.\n\n"
        @"The previous value has been kept.", text];
    [a addButtonWithTitle:@"OK"];
    [a runModal];
}

// setValueForDisplay: asks for an own value from 0.0 to 1.0. Returns the value as text (0.0, 1.0 or for instance 0.35), nil when cancelled.
- (NSString*)askSetValueForDisplay:(NSString*)initial {
    NSString* shown = initial;
    for (;;) {
        NSAlert* a = [NSAlert new];
        a.alertStyle = NSAlertStyleInformational;
        a.messageText = @"setValueForDisplay: own value";
        a.informativeText = @"Enter a value from 0.0 to 1.0 with one decimal (0.0, 0.1, 0.2 ... 1.0). A comma or a point can be used.";
        NSTextField* f = [[NSTextField alloc] initWithFrame:NSMakeRect(0, 0, 200, 24)];
        f.stringValue = shown ?: @"";
        a.accessoryView = f;
        [a addButtonWithTitle:@"OK"];
        [a addButtonWithTitle:@"Cancel"];
        a.window.initialFirstResponder = f;
        if ([a runModal] != NSAlertFirstButtonReturn) return nil;
        NSString* t = [f.stringValue stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        NSString* tt = [t stringByReplacingOccurrencesOfString:@"," withString:@"."];
        NSRegularExpression* re = [NSRegularExpression regularExpressionWithPattern:@"^(0(\\.[0-9])?|1(\\.0)?|\\.[0-9])$" options:0 error:nil];
        if ([re numberOfMatchesInString:tt options:0 range:NSMakeRange(0, tt.length)] == 1) {
            const double v = tt.doubleValue;
            if (v == 0.0) return @"0.0";
            if (v == 1.0) return @"1.0";
            return [NSString stringWithUTF8String:num(v).c_str()];
        }
        NSAlert* wa = [NSAlert new];
        wa.alertStyle = NSAlertStyleWarning;
        wa.messageText = @"Invalid value";
        wa.informativeText = [NSString stringWithFormat:@"\"%@\" is not allowed.\n\nsetValueForDisplay must be a number from 0.0 to 1.0 with only one decimal, for example 0.0, 0.3, 0.5 or 1.0.", t];
        [wa addButtonWithTitle:@"OK"];
        [wa runModal];
        shown = t;
    }
}

- (void)showInvalidValueWarning:(NSString*)text {
    NSAlert* a = [NSAlert new];
    a.alertStyle = NSAlertStyleWarning;
    a.messageText = @"Invalid value";
    a.informativeText = [NSString stringWithFormat:
        @"\"%@\" is not allowed.\n\n"
        @"The value must be a number from 0 to 1 with at most 6 decimals, for example 0, 0.5, 0.123456 or 1.\n"
        @"Use '.' or ',' as the decimal separator. Letters, negative numbers and values above 1 are not allowed.\n\n"
        @"The previous value has been kept.", text];
    [a addButtonWithTitle:@"OK"];
    [a runModal];
}

// ---------- Dialogs (osascript, because NSOpenPanel did not show on this Mac) ----------

// Returns trimmed output, or nil if cancelled/failed (errorText is set only for real failures)
- (NSString*)runOsascript:(NSString*)script error:(NSString**)errorText {
    if (errorText) *errorText = nil;
    NSTask* task = [NSTask new];
    task.executableURL = [NSURL fileURLWithPath:@"/usr/bin/osascript"];
    task.arguments = @[@"-e", script];
    NSPipe* outPipe = [NSPipe pipe];
    task.standardOutput = outPipe;
    task.standardError = [NSPipe pipe];

    NSError* terr = nil;
    if (![task launchAndReturnError:&terr]) {
        if (errorText) *errorText = [NSString stringWithFormat:@"Error: could not open dialog (%@)", terr.localizedDescription];
        return nil;
    }
    NSData* data = [outPipe.fileHandleForReading readDataToEndOfFile];
    [task waitUntilExit];
    if (task.terminationStatus != 0) return nil;
    NSString* out = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    out = [out stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    return out.length ? out : nil;
}

// Returns the chosen file path with the given extension, or nil (status is updated)
- (NSString*)chooseFileWithPrompt:(NSString*)prompt location:(NSString*)loc extension:(NSString*)ext {
    NSString* script = [NSString stringWithFormat:
        @"POSIX path of (choose file with prompt \"%@\" default location (POSIX file \"%@\"))",
        asEscape(prompt), asEscape(loc)];
    NSString* err = nil;
    NSString* path = [self runOsascript:script error:&err];
    if (!path) { [self setStatusText:err ? err : @"No file selected."]; return nil; }
    while (path.length > 1 && [path hasSuffix:@"/"]) path = [path substringToIndex:path.length - 1];
    if (![path.pathExtension.lowercaseString isEqualToString:ext]) {
        [self setStatusText:[NSString stringWithFormat:@"Please choose a file ending in .%@", ext]];
        return nil;
    }
    return path;
}

// Shows a list and returns the chosen index, or -1 if cancelled
- (int)chooseClassFrom:(const std::vector<std::string>&)names {
    NSMutableArray* items = [NSMutableArray array];
    for (size_t i = 0; i < names.size(); ++i) {
        NSString* nm = [NSString stringWithUTF8String:names[i].c_str()];
        if (!nm) nm = @"(unnamed)";
        nm = asEscape(nm);
        [items addObject:[NSString stringWithFormat:@"\"%zu. %@\"", i + 1, nm]];
    }
    NSString* script = [NSString stringWithFormat:
        @"choose from list {%@} with prompt \"This file contains several plugins. Choose one:\" with title \"SCmapper\" OK button name \"Choose\" cancel button name \"Cancel\"",
        [items componentsJoinedByString:@", "]];

    NSString* err = nil;
    NSString* out = [self runOsascript:script error:&err];
    if (!out || [out isEqualToString:@"false"]) return -1;
    int n = [[[out componentsSeparatedByString:@"."] firstObject] intValue];
    if (n < 1 || n > (int)names.size()) return -1;
    return n - 1;
}

// Asks for a file name to save under. Returns the path or nil.
- (NSString*)askSaveNameWithDefault:(NSString*)name inDirectory:(NSString*)dir {
    NSString* script = [NSString stringWithFormat:
        @"POSIX path of (choose file name with prompt \"Save JSON file\" default name \"%@\" default location (POSIX file \"%@\"))",
        asEscape(name), asEscape(dir)];
    NSString* err = nil;
    NSString* p = [self runOsascript:script error:&err];
    if (!p) { if (err) [self setStatusText:err]; return nil; }
    if (![p.pathExtension.lowercaseString isEqualToString:@"json"]) {
        p = [p stringByAppendingString:@".json"];
        if ([[NSFileManager defaultManager] fileExistsAtPath:p]) {
            NSAlert* a = [NSAlert new];
            a.alertStyle = NSAlertStyleWarning;
            a.messageText = @"Replace existing file?";
            a.informativeText = [NSString stringWithFormat:@"%@ already exists.", p.lastPathComponent];
            [a addButtonWithTitle:@"Replace"];
            [a addButtonWithTitle:@"Cancel"];
            if ([a runModal] != NSAlertFirstButtonReturn) return nil;
        }
    }
    return p;
}

// ---------- Actions ----------

// Anything not saved? (a plugin opened but not saved yet, or changes since the file was opened/saved)
- (BOOL)hasUnsavedChanges {
    if (_entries.empty()) return NO;
    if (!_hasSnapshot) return YES;
    return serializeMaps(_entries) != _savedSnapshot;
}

// YES = go ahead and replace what is open
- (BOOL)confirmDiscardChanges {
    if (![self hasUnsavedChanges]) return YES;
    NSAlert* a = [NSAlert new];
    a.alertStyle = NSAlertStyleWarning;
    a.messageText = @"Not saved";
    a.informativeText = _hasSnapshot
        ? @"The open file has changes that have not been saved.\n\nIf you continue, the changes are lost."
        : @"The open plugin has not been saved as a .json file.\n\nIf you continue, it is lost.";
    [a addButtonWithTitle:@"Cancel"];
    [a addButtonWithTitle:@"Continue without saving"];
    return [a runModal] == NSAlertSecondButtonReturn;
}

- (void)openPlugin:(id)sender {
    [self setButtonsEnabled:NO];
    [self setStatusText:@"Opening file chooser..."];
    NSString* path = [self chooseFileWithPrompt:@"Choose a VST3 plugin"
                                       location:@"/Library/Audio/Plug-Ins/VST3"
                                      extension:@"vst3"];
    [self openPluginAtPath:path className:nil];
}

// Opens the plugin in the file at path (nil = nothing). className picks one plugin when the file holds several.
- (void)openPluginAtPath:(NSString*)path className:(NSString*)cn {
    [self setButtonsEnabled:NO];
    if (path && ![self confirmDiscardChanges]) { [self setStatusText:@"Cancelled - nothing was opened."]; path = nil; }
    if (path) {
        std::vector<std::string> names;
        std::string err;
        int index = 0;
        bool proceed = true;
        if (!listClasses(path, names, err)) {
            [self setStatusText:[NSString stringWithFormat:@"Error: %s", err.c_str()]];
            proceed = false;
        } else if (names.size() > 1) {
            int hit = -1;
            for (size_t i = 0; cn.length && i < names.size(); ++i)
                if ([[NSString stringWithUTF8String:names[i].c_str()] isEqualToString:cn]) { hit = (int)i; break; }
            if (hit >= 0) index = hit;
            else {
                [self setStatusText:@"This file contains several plugins - choose one..."];
                index = [self chooseClassFrom:names];
                if (index < 0) { [self setStatusText:@"No plugin selected."]; proceed = false; }
            }
        }
        if (proceed) {
            [self setStatusText:[NSString stringWithFormat:@"Reading parameters from %@ ...", path.lastPathComponent]];
            Entry entry;
            if (loadPlugin(path, index, entry, err)) {
                [self closeGuiClosingWindow:YES];
                _pluginPath = path;
                _pluginClass = index;
                _guiLocatedId = nil;
                _extParams.clear();
                _entries.clear();
                gTopExtras.clear();
                const int trimFlags = trimMidiHelpers(entry);        // MIDI parameters at the end and ids above 999 are left out automatically
                _entries.push_back(entry);
                _cur = 0;
                _pluginDefaults = entry;
                _hasPluginDefaults = YES;
                [self refreshDefaults];
                _hasClip = NO;
                _filePath = nil;
                _noParamIdOk = NO;
                _hasSnapshot = NO;
                [self resetHistory];
                [self refreshView];
                const size_t shownN = visibleParamCount(entry);
                NSMutableString* trimNote = [NSMutableString string];
                if (trimFlags & 1) [trimNote appendString:@" MIDI parameters at the end were left out automatically."];
                if (trimFlags & 2) [trimNote appendString:@" Console 1 cannot use ids above 999, so \"last id\" is set to 999."];
                [self setStatusText:[NSString stringWithFormat:
                    @"Loaded %@ (%zu parameters).%@ Use Save to create the JSON file.",
                    path.lastPathComponent, shownN, trimNote]];
            } else {
                [self setStatusText:[NSString stringWithFormat:@"Error: %s", err.c_str()]];
            }
        }
    }
    [self setButtonsEnabled:YES];
}

- (void)openJson:(id)sender {
    [self setButtonsEnabled:NO];
    [self setStatusText:@"Opening file chooser..."];
    NSString* path = [self chooseFileWithPrompt:@"Choose a JSON file"
                                       location:desktopPath()
                                      extension:@"json"];
    [self openJsonAtPath:path];
}

// Opens a .json file (the dialog, drag and drop and the Dock all use this). nil = nothing was chosen.
- (void)openJsonAtPath:(NSString*)path {
    [self setButtonsEnabled:NO];
    if (path && ![self confirmDiscardChanges]) { [self setStatusText:@"Cancelled - nothing was opened."]; path = nil; }
    if (path) {
        std::vector<Entry> parsed;
        std::string err;
        bool parsedOk = parseJSONFile(path, parsed, err);
        if (!parsedOk) {
            NSString* raw = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:nil];
            NSUInteger nComma = 0;
            NSString* fixedRaw = raw ? removeTrailingCommas(raw, &nComma) : nil;
            if (nComma) {
                NSAlert* ca = [NSAlert new];
                ca.alertStyle = NSAlertStyleWarning;
                ca.messageText = @"The file has extra commas";
                ca.informativeText = [NSString stringWithFormat:
                    @"%lu extra comma%@ right before a } or ] - that is not valid JSON, so the file cannot be opened as it is.\n\n"
                    @"Remove %@ and open the file? The original is saved first in ~/Library/Application Support/SCmapper/CheckBackups (File > Manage Check Backups... removes it later).",
                    (unsigned long)nComma, nComma == 1 ? @"" : @"s", nComma == 1 ? @"it" : @"them"];
                [ca addButtonWithTitle:@"Fix commas and open"];
                [ca addButtonWithTitle:@"Cancel"];
                if ([ca runModal] == NSAlertFirstButtonReturn) {
                    NSDateFormatter* bdf = [NSDateFormatter new];
                    bdf.dateFormat = @"yyyyMMdd-HHmmss";
                    NSString* bp = [[[NSHomeDirectory() stringByAppendingPathComponent:@"Library/Application Support/SCmapper/CheckBackups"]
                                     stringByAppendingPathComponent:[bdf stringFromDate:[NSDate date]]] stringByAppendingPathComponent:path.lastPathComponent];
                    NSFileManager* bfm = [NSFileManager defaultManager];
                    [bfm createDirectoryAtPath:[bp stringByDeletingLastPathComponent] withIntermediateDirectories:YES attributes:nil error:nil];
                    [bfm removeItemAtPath:bp error:nil];
                    if ([bfm copyItemAtPath:path toPath:bp error:nil] && [fixedRaw writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:nil]) {
                        parsed.clear();
                        err.clear();
                        parsedOk = parseJSONFile(path, parsed, err);
                    } else {
                        err = "The commas could not be removed (the file could not be backed up or saved).";
                    }
                } else {
                    [self setButtonsEnabled:YES];
                    [self setStatusText:@"Cancelled - nothing was opened."];
                    return;
                }
            }
        }
        if (parsedOk) {
            _entries = parsed;
            _cur = 0;
            [self closeGuiClosingWindow:YES];
            _pluginPath = nil;
            _guiLocatedId = nil;
            _extParams.clear();
            gParamType.clear();
            _hasPluginDefaults = NO;
            _hasClip = NO;
            _filePath = path;
            _noParamIdOk = [path.lastPathComponent hasPrefix:@"SCMap"];
            _savedSnapshot = serializeMaps(_entries);
            _hasSnapshot = YES;
            [self resetHistory];
            [self setStatusText:@"Reading the plugin's default values ..."];
            [self refreshDefaults];
            [self refreshView];
            NSString* msg = [NSString stringWithFormat:@"Opened %@ (%zu parameters).",
                             path.lastPathComponent, _entries[_cur].params.size()];
            if (_entries.size() > 1)
                msg = [msg stringByAppendingFormat:
                       @" The file contains %zu maps - use the tabs above the table.", _entries.size()];
            {
                NSUInteger badSet = 0;
                for (const Entry& en : _entries)
                    for (size_t pi = 0; pi < visibleParamCount(en); ++pi)
                        if (setValueForDisplayInvalid(en.params[pi].setValueForDisplay)) ++badSet;
                if (badSet)
                    msg = [msg stringByAppendingFormat:@"   -   %lu setValueForDisplay value%@ not valid (yellow). Fix %@ before saving.",
                           (unsigned long)badSet, badSet == 1 ? @" is" : @"s are", badSet == 1 ? @"it" : @"them"];
            }
            size_t nIncomplete = 0;
            NSInteger firstBadMap = -1;
            for (size_t ei = 0; ei < _entries.size(); ++ei)
                for (size_t pi = 0; pi < visibleParamCount(_entries[ei]); ++pi)
                    if (!missingFieldsText(_entries[ei].params[pi], _noParamIdOk).empty()) {
                        ++nIncomplete;
                        if (firstBadMap < 0) firstBadMap = (NSInteger)ei;
                    }
            if (nIncomplete)
                msg = [msg stringByAppendingFormat:@"   -   %zu parameter%s incomplete (yellow).", nIncomplete, nIncomplete == 1 ? " is" : "s are"];
            [self setStatusText:msg];
            if (nIncomplete) {
                if (firstBadMap >= 0 && firstBadMap != _cur) { _cur = firstBadMap; [self refreshView]; }
                NSAlert* ia = [NSAlert new];
                ia.alertStyle = NSAlertStyleWarning;
                ia.messageText = @"Some parameters are incomplete";
                ia.informativeText = [NSString stringWithFormat:
                    @"%zu parameter%s a missing id, paramId, name or value (yellow in the table). The file cannot be saved until they are filled in.\n\n"
                    @"The plugin can fill in most of them: it is looked up in the VST3 folders and the missing fields are taken from its parameter list. "
                    @"You see what will be filled in before anything is changed. (You can also do it later: Edit > Complete Missing Fields from Plugin.)",
                    nIncomplete, nIncomplete == 1 ? " has" : "s have"];
                [ia addButtonWithTitle:@"Complete from plugin..."];
                [ia addButtonWithTitle:@"Later"];
                if ([ia runModal] == NSAlertFirstButtonReturn) [self completeFromPlugin:nil];
            }
            std::string dupText = duplicateMapsToText(_entries);
            if (!dupText.empty()) {
                NSAlert* a = [NSAlert new];
                a.alertStyle = NSAlertStyleWarning;
                a.messageText = @"The same mapsTo is used more than once";
                a.informativeText = [NSString stringWithFormat:@"%s\nEach mapsTo should only be used once in a map. Change one of them in the mapsTo column.",
                                     dupText.c_str()];
                [a addButtonWithTitle:@"OK"];
                [a runModal];
            }
        } else {
            [self setStatusText:[NSString stringWithFormat:@"Could not open %@ - see the message.", path.lastPathComponent]];
            NSAlert* a = [NSAlert new];
            a.alertStyle = NSAlertStyleWarning;
            a.messageText = [NSString stringWithFormat:@"Could not open %@", path.lastPathComponent];
            a.informativeText = [NSString stringWithUTF8String:err.c_str()] ?: @"Unknown error";
            [a addButtonWithTitle:@"OK"];
            [a runModal];
        }
    }
    [self setButtonsEnabled:YES];
}

- (void)save:(id)sender {
    if (_entries.empty()) return;
    [_window makeFirstResponder:nil];   // commit a value that is still being edited

    {   // Console 1 reports an error for ids above 999
        NSMutableArray* high = [NSMutableArray array];
        for (const Entry& en : _entries) {
            long long top = en.fakeThreshold ? fakeThresholdId(en) : -1;
            const size_t vis = visibleParamCount(en);
            for (size_t pi = 0; pi < vis; ++pi) top = MAX(top, en.params[pi].id);
            if (top > kConsoleMaxId) [high addObject:[NSString stringWithFormat:@"%s: highest id is %lld", en.mapName.c_str(), top]];
        }
        if (high.count > 0) {
            NSAlert* a = [NSAlert new];
            a.alertStyle = NSAlertStyleWarning;
            a.messageText = @"Ids above 999";
            a.informativeText = [NSString stringWithFormat:
                @"Ids above 999 are not accepted by Console 1 (it reports an error). Lower \"last id\" to 999 (998 with FakeThreshold) before saving.\n\n%@\n\nSave anyway?",
                [high componentsJoinedByString:@"\n"]];
            [a addButtonWithTitle:@"Cancel"];
            [a addButtonWithTitle:@"Save anyway"];
            if ([a runModal] != NSAlertSecondButtonReturn) { [self setStatusText:@"Not saved. Lower \"last id\" to 999 first."]; return; }
        }
    }

    {
        NSMutableArray* single = [NSMutableArray array];
        for (const Entry& en : _entries) {
            const size_t vis = visibleParamCount(en);
            for (size_t pi = 0; pi < vis; ++pi) {
                const Param& pp = en.params[pi];
                if (pp.hasMin == pp.hasMax) continue;
                NSString* where = _entries.size() > 1 ? [NSString stringWithFormat:@" (map %s)", en.mapName.c_str()] : @"";
                [single addObject:[NSString stringWithFormat:@"id %lld%@, %s:  only %s", pp.id, where, pp.name.c_str(), pp.hasMin ? "minValue" : "maxValue"]];
            }
        }
        if (single.count > 0) {
            NSUInteger shown = MIN(single.count, (NSUInteger)15);
            NSString* list = [[single subarrayWithRange:NSMakeRange(0, shown)] componentsJoinedByString:@"\n"];
            if (single.count > shown) list = [list stringByAppendingFormat:@"\n... (%lu in total)", (unsigned long)single.count];
            NSAlert* a = [NSAlert new];
            a.alertStyle = NSAlertStyleWarning;
            a.messageText = @"Only one of minValue and maxValue is filled in";
            a.informativeText = [NSString stringWithFormat:
                @"This works in Console 1: a missing minValue counts as 0.0 and a missing maxValue as 1.0, and the value is placed inside that range "
                @"(value 0.5 with minValue 0.6 becomes 0.8). Make sure it is what you want.\n\n%@\n\nSave anyway?", list];
            [a addButtonWithTitle:@"Save anyway"];
            [a addButtonWithTitle:@"Cancel"];
            if ([a runModal] != NSAlertFirstButtonReturn) { [self setStatusText:@"Not saved."]; return; }
        }
    }

    {
        NSMutableArray* bad = [NSMutableArray array];
        for (const Entry& en : _entries) {
            const size_t vis = visibleParamCount(en);
            for (size_t pi = 0; pi < vis; ++pi) {
                const Param& pp = en.params[pi];
                const std::string miss = missingFieldsText(pp, _noParamIdOk);
                if (miss.empty()) continue;
                NSString* where = _entries.size() > 1 ? [NSString stringWithFormat:@"map %s, ", en.mapName.c_str()] : @"";
                NSString* who = !pp.missName ? [NSString stringWithFormat:@" \"%s\"", pp.name.c_str()] : @"";
                [bad addObject:[NSString stringWithFormat:@"%@parameter number %zu%@: missing %s", where, pi + 1, who, miss.c_str()]];
            }
        }
        if (bad.count > 0) {
            NSUInteger shown = MIN(bad.count, (NSUInteger)15);
            NSString* list = [[bad subarrayWithRange:NSMakeRange(0, shown)] componentsJoinedByString:@"\n"];
            if (bad.count > shown) list = [list stringByAppendingFormat:@"\n... (%lu in total)", (unsigned long)bad.count];
            NSAlert* a = [NSAlert new];
            a.alertStyle = NSAlertStyleWarning;
            a.messageText = @"Some parameters are incomplete";
            a.informativeText = [NSString stringWithFormat:
                @"id, paramId, name and value must be there for every parameter. The incomplete cells are yellow. "
                @"Press \"Complete from plugin...\" (the plugin must be installed), or type a value yourself.\n\n%@\n\nThe file has not been saved.", list];
            [a addButtonWithTitle:@"OK"];
            [a addButtonWithTitle:@"Complete from plugin..."];
            const NSModalResponse r = [a runModal];
            [self setStatusText:@"Not saved: some parameters are incomplete."];
            if (r == NSAlertSecondButtonReturn) [self completeFromPlugin:nil];
            return;
        }
    }

    {
        NSMutableArray* bad = [NSMutableArray array];
        for (const Entry& en : _entries) {
            const size_t vis = visibleParamCount(en);
            for (size_t pi = 0; pi < vis; ++pi) {
                const Param& pp = en.params[pi];
                if (!setValueForDisplayInvalid(pp.setValueForDisplay)) continue;
                NSString* where = _entries.size() > 1 ? [NSString stringWithFormat:@" (map %s)", en.mapName.c_str()] : @"";
                [bad addObject:[NSString stringWithFormat:@"id %lld%@, %s:  %s", pp.id, where, pp.name.c_str(), pp.setValueForDisplay.c_str()]];
            }
        }
        if (bad.count > 0) {
            NSUInteger shown = MIN(bad.count, (NSUInteger)15);
            NSString* list = [[bad subarrayWithRange:NSMakeRange(0, shown)] componentsJoinedByString:@"\n"];
            if (bad.count > shown) list = [list stringByAppendingFormat:@"\n... (%lu in total)", (unsigned long)bad.count];
            NSAlert* a = [NSAlert new];
            a.alertStyle = NSAlertStyleWarning;
            a.messageText = @"setValueForDisplay is not valid";
            a.informativeText = [NSString stringWithFormat:
                @"setValueForDisplay must be a number from 0.0 to 1.0 with one decimal (or blank, which leaves the line out). The cells with a wrong value are yellow in the table - "
                @"choose 0.0, 1.0, blank or \"Enter own value...\" there.\n\n%@\n\nThe file has not been saved.", list];
            [a addButtonWithTitle:@"OK"];
            [a runModal];
            [self setStatusText:@"Not saved: setValueForDisplay must be a number from 0.0 to 1.0 with one decimal."];
            return;
        }
    }

    {
        std::string dup;
        for (size_t i = 0; i < _entries.size() && dup.empty(); ++i)
            for (size_t j = i + 1; j < _entries.size(); ++j)
                if (_entries[i].mapName == _entries[j].mapName) { dup = _entries[i].mapName; break; }
        if (!dup.empty()) {
            NSAlert* a = [NSAlert new];
            a.alertStyle = NSAlertStyleWarning;
            a.messageText = @"Two maps have the same mapName";
            a.informativeText = [NSString stringWithFormat:
                @"More than one map is called \"%s\". Every map needs its own mapName.\n\nRename one of them (the mapName field to the right) and save again.\n\nThe file has not been saved.", dup.c_str()];
            [a addButtonWithTitle:@"OK"];
            [a runModal];
            [self setStatusText:@"Not saved: two maps have the same mapName."];
            return;
        }
    }

    {
        std::string dupd;
        for (size_t i = 0; i < _entries.size() && dupd.empty(); ++i)
            for (size_t j = i + 1; j < _entries.size(); ++j)
                if (_entries[i].mapType == _entries[j].mapType && effectiveDisplayName(_entries[i]) == effectiveDisplayName(_entries[j])) { dupd = effectiveDisplayName(_entries[i]); break; }
        if (!dupd.empty()) {
            NSAlert* a = [NSAlert new];
            a.alertStyle = NSAlertStyleWarning;
            a.messageText = @"Two maps have the same displayName and mapType";
            a.informativeText = [NSString stringWithFormat:
                @"More than one map with the same mapType has the displayName \"%s\". Maps of the same mapType need different displayNames.\n\nChange one of them (the displayName field to the right) and save again.\n\nThe file has not been saved.", dupd.c_str()];
            [a addButtonWithTitle:@"OK"];
            [a runModal];
            [self setStatusText:@"Not saved: two maps with the same mapType have the same displayName."];
            return;
        }
    }

    {
        std::string warn = duplicateMapsToText(_entries);
        if (!warn.empty()) {
            NSAlert* a = [NSAlert new];
            a.alertStyle = NSAlertStyleWarning;
            a.messageText = @"Check before saving";
            NSString* body = @"";
            if (!warn.empty()) body = [body stringByAppendingFormat:@"The same mapsTo is used more than once:\n%s\n", warn.c_str()];
            a.informativeText = body;
            [a addButtonWithTitle:@"Save anyway"];
            [a addButtonWithTitle:@"Cancel"];
            [a.buttons[1] setKeyEquivalent:@"\033"];
            if ([a runModal] != NSAlertFirstButtonReturn) { [self setStatusText:@"Not saved - check the points in the message."]; return; }
        }
    }

    NSString* folder = scMapsFolder();
    if (!folder) {
        NSAlert* fa = [NSAlert new];
        fa.alertStyle = NSAlertStyleWarning;
        fa.messageText = @"The SCMaps folder could not be made";
        fa.informativeText = @"~/Library/Application Support/Softube/SCMaps could not be created, so the file has not been saved. Use File > Save As... to save somewhere else.";
        [fa addButtonWithTitle:@"OK"];
        [fa runModal];
        [self setStatusText:@"Not saved: the SCMaps folder could not be made."];
        return;
    }
    NSString* target = nil;
    BOOL fromFolderName = NO;                        // the name is made here (not chosen in a dialog)
    const BOOL asAsked = _saveAsAsked;
    _saveAsAsked = NO;
    NSString* defName = _filePath ? _filePath.lastPathComponent : defaultFileNameFor(_entries[_cur].vendor, _entries[_cur].pluginName);
    if (asAsked) {
        target = [self askSaveNameWithDefault:defName inDirectory:folder];
    } else if (_filePath && scSameFolder(_filePath.stringByDeletingLastPathComponent, folder)) {
        target = _filePath;                          // already in the SCMaps folder: saved over (the old version goes to Backups)
    } else if (_filePath) {                          // a file from somewhere else
        NSAlert* a = [NSAlert new];
        a.alertStyle = NSAlertStyleInformational;
        a.messageText = @"Where should the map be saved?";
        a.informativeText = [NSString stringWithFormat:@"This file is not in the SCMaps folder:\n\n%@", _filePath];
        [a addButtonWithTitle:@"Save in SCMaps folder"];
        [a addButtonWithTitle:@"Overwrite the original"];
        [a addButtonWithTitle:@"Cancel"];
        const NSModalResponse r = [a runModal];
        if (r == NSAlertFirstButtonReturn) { target = [folder stringByAppendingPathComponent:defName]; fromFolderName = YES; }
        else if (r == NSAlertSecondButtonReturn) target = _filePath;
    } else {
        target = [folder stringByAppendingPathComponent:defName];
        fromFolderName = YES;
    }
    if (target && fromFolderName && [[NSFileManager defaultManager] fileExistsAtPath:target]) {
        NSAlert* a = [NSAlert new];
        a.alertStyle = NSAlertStyleWarning;
        a.messageText = @"A map with this file name already exists";
        a.informativeText = [NSString stringWithFormat:@"%@ is already in the SCMaps folder. If you replace it, the old file is kept in Backups (File > Restore from Backup...).", target.lastPathComponent];
        [a addButtonWithTitle:@"Replace"];
        [a addButtonWithTitle:@"Choose another name..."];
        [a addButtonWithTitle:@"Cancel"];
        const NSModalResponse r = [a runModal];
        if (r == NSAlertSecondButtonReturn) target = [self askSaveNameWithDefault:target.lastPathComponent inDirectory:folder];
        else if (r != NSAlertFirstButtonReturn) target = nil;
    }
    if (!target) { [self setStatusText:@"Not saved."]; return; }

    std::string text = serializeMaps(_entries);
    {   // the version on disk is kept before it is overwritten
        NSString* oldText = [NSString stringWithContentsOfFile:target encoding:NSUTF8StringEncoding error:nil];
        NSString* newText = [NSString stringWithUTF8String:text.c_str()];
        if (oldText && ![oldText isEqualToString:newText]) scBackupFile(target);
    }
    NSError* werr = nil;
    BOOL ok = [[NSString stringWithUTF8String:text.c_str()] writeToFile:target
                                                             atomically:YES
                                                               encoding:NSUTF8StringEncoding
                                                                  error:&werr];
    if (!ok) {
        [self setStatusText:[NSString stringWithFormat:@"Error: could not save file (%@)", werr.localizedDescription]];
        return;
    }
    _filePath = target;
    _savedSnapshot = text;
    _hasSnapshot = YES;
    [self updateSaveButton];
    NSUInteger longCount = 0;
    for (const Entry& en : _entries)
        for (const Param& pp : en.params) {
            if (pp.displayName.empty()) continue;
            NSString* dn = [NSString stringWithUTF8String:pp.displayName.c_str()];
            if (dn && charCount(dn) > kMaxDisplayNameChars) ++longCount;
        }
    NSString* longNote = longCount
        ? [NSString stringWithFormat:@"   -   %lu displayName%@ longer than %lu characters (cut off on Console 1)",
           (unsigned long)longCount, longCount == 1 ? @" is" : @"s are", (unsigned long)kMaxDisplayNameChars]
        : @"";
    [self setStatusText:[NSString stringWithFormat:@"Saved: %@%@", target, longNote]];
    [self reloadPluginList];                                    // the new map gives its plugin a tick
}

@end

int main(int argc, const char* argv[]) {
    if (argc >= 4 && strcmp(argv[1], "--list") == 0) return scListMode(argv[2], argv[3]);   // hidden helper mode (no window)
    @autoreleasepool {
        NSApplication* app = [NSApplication sharedApplication];
        [app setActivationPolicy:NSApplicationActivationPolicyRegular];

        AppDelegate* d = [AppDelegate new];

        NSMenu* bar = [NSMenu new];

        // SCmapper menu
        NSMenuItem* appItem = [NSMenuItem new];
        [bar addItem:appItem];
        NSMenu* appMenu = [[NSMenu alloc] initWithTitle:@"SCmapper"];
        NSMenuItem* miAbout = [appMenu addItemWithTitle:@"About SCmapper" action:@selector(showAbout:) keyEquivalent:@""];
        miAbout.target = d;
        [appMenu addItem:[NSMenuItem separatorItem]];
        [appMenu addItemWithTitle:@"Hide SCmapper" action:@selector(hide:) keyEquivalent:@"h"];
        NSMenuItem* hideOthers = [appMenu addItemWithTitle:@"Hide Others" action:@selector(hideOtherApplications:) keyEquivalent:@"h"];
        hideOthers.keyEquivalentModifierMask = NSEventModifierFlagCommand | NSEventModifierFlagOption;
        [appMenu addItemWithTitle:@"Show All" action:@selector(unhideAllApplications:) keyEquivalent:@""];
        [appMenu addItem:[NSMenuItem separatorItem]];
        [appMenu addItemWithTitle:@"Quit SCmapper" action:@selector(terminate:) keyEquivalent:@"q"];
        appItem.submenu = appMenu;

        // File menu
        NSMenuItem* fileItem = [NSMenuItem new];
        [bar addItem:fileItem];
        NSMenu* file = [[NSMenu alloc] initWithTitle:@"File"];
        NSMenuItem* miOpenPlugin = [file addItemWithTitle:@"Open Plugin\u2026" action:@selector(openPlugin:) keyEquivalent:@"o"];
        miOpenPlugin.target = d;
        NSMenuItem* miOpenJson = [file addItemWithTitle:@"Open JSON\u2026" action:@selector(openJson:) keyEquivalent:@"O"];   // Shift+Cmd+O
        miOpenJson.target = d;
        NSMenuItem* miScan = [file addItemWithTitle:@"Scan Installed Plugins..." action:@selector(scanInstalled:) keyEquivalent:@""];
        miScan.target = d;
        [file addItem:[NSMenuItem separatorItem]];
        NSMenuItem* miSave = [file addItemWithTitle:@"Save\u2026" action:@selector(save:) keyEquivalent:@"s"];
        miSave.target = d;
        NSMenuItem* miSaveAs = [file addItemWithTitle:@"Save As\u2026" action:@selector(saveAs:) keyEquivalent:@"S"];       // Shift+Cmd+S
        miSaveAs.target = d;
        NSMenuItem* miRestore = [file addItemWithTitle:@"Restore from Backup\u2026" action:@selector(restoreBackup:) keyEquivalent:@""];
        miRestore.target = d;
        NSMenuItem* miFolder = [file addItemWithTitle:@"Show Maps Folder in Finder" action:@selector(showMapsFolder:) keyEquivalent:@""];
        miFolder.target = d;
        [file addItem:[NSMenuItem separatorItem]];
        NSMenuItem* miCheck = [file addItemWithTitle:@"Check Folder of .json Files\u2026" action:@selector(checkFolder:) keyEquivalent:@""];
        miCheck.target = d;
        NSMenuItem* miCheckFile = [file addItemWithTitle:@"Check One .json File..." action:@selector(checkFile:) keyEquivalent:@""];
        miCheckFile.target = d;
        NSMenuItem* miBk = [file addItemWithTitle:@"Manage Check Backups..." action:@selector(manageBackups:) keyEquivalent:@""];
        miBk.target = d;
        [file addItem:[NSMenuItem separatorItem]];
        [file addItemWithTitle:@"Close Window" action:@selector(performClose:) keyEquivalent:@"w"];
        fileItem.submenu = file;

        // Edit menu: Undo/Redo (the app's own, or the typing in a field), and copy/paste while editing a value
        NSMenuItem* editItem = [NSMenuItem new];
        [bar addItem:editItem];
        NSMenu* edit = [[NSMenu alloc] initWithTitle:@"Edit"];
        NSMenuItem* miUndo = [edit addItemWithTitle:@"Undo" action:@selector(menuUndo:) keyEquivalent:@"z"];
        miUndo.target = d;
        NSMenuItem* miRedo = [edit addItemWithTitle:@"Redo" action:@selector(menuRedo:) keyEquivalent:@"Z"];   // Shift+Cmd+Z
        miRedo.target = d;
        [edit addItem:[NSMenuItem separatorItem]];
        [edit addItemWithTitle:@"Cut" action:@selector(cut:) keyEquivalent:@"x"];
        [edit addItemWithTitle:@"Copy" action:@selector(copy:) keyEquivalent:@"c"];
        [edit addItemWithTitle:@"Paste" action:@selector(paste:) keyEquivalent:@"v"];
        [edit addItemWithTitle:@"Select All" action:@selector(selectAll:) keyEquivalent:@"a"];
        [edit addItem:[NSMenuItem separatorItem]];
        NSMenuItem* miFind = [edit addItemWithTitle:@"Find in table\u2026" action:@selector(focusFilter:) keyEquivalent:@"f"];
        miFind.target = d;
        NSMenuItem* miComplete = [edit addItemWithTitle:@"Complete Missing Fields from Plugin..." action:@selector(completeFromPlugin:) keyEquivalent:@""];
        miComplete.target = d;
        NSMenuItem* miReset = [edit addItemWithTitle:@"Reset Values to Plugin Defaults..." action:@selector(resetValuesToPlugin:) keyEquivalent:@""];
        miReset.target = d;
        editItem.submenu = edit;

        // View menu: plugin GUI and help line
        NSMenuItem* viewItem = [NSMenuItem new];
        [bar addItem:viewItem];
        NSMenu* viewMenu = [[NSMenu alloc] initWithTitle:@"View"];
        NSMenuItem* miGui = [viewMenu addItemWithTitle:@"Open/Close Plugin GUI" action:@selector(toggleGui:) keyEquivalent:@"g"];
        miGui.target = d;
        NSMenuItem* miHelp = [viewMenu addItemWithTitle:@"Show/Hide Help Line" action:@selector(menuHelpToggle:) keyEquivalent:@"/"];
        miHelp.target = d;
        viewItem.submenu = viewMenu;

        // Window menu
        NSMenuItem* windowItem = [NSMenuItem new];
        [bar addItem:windowItem];
        NSMenu* windowMenu = [[NSMenu alloc] initWithTitle:@"Window"];
        [windowMenu addItemWithTitle:@"Minimize" action:@selector(performMiniaturize:) keyEquivalent:@"m"];
        [windowMenu addItemWithTitle:@"Zoom" action:@selector(performZoom:) keyEquivalent:@""];
        windowItem.submenu = windowMenu;
        app.windowsMenu = windowMenu;

        // Help menu
        NSMenuItem* helpItem = [NSMenuItem new];
        [bar addItem:helpItem];
        NSMenu* helpMenu = [[NSMenu alloc] initWithTitle:@"Help"];
        NSMenuItem* miGuide = [helpMenu addItemWithTitle:@"SCmapper Guide" action:@selector(openGuide:) keyEquivalent:@"?"];   // Cmd+?
        miGuide.target = d;
        helpItem.submenu = helpMenu;
        app.helpMenu = helpMenu;

        app.mainMenu = bar;

        app.delegate = d;
        [app activateIgnoringOtherApps:YES];
        [app run];
    }
    return 0;
}
