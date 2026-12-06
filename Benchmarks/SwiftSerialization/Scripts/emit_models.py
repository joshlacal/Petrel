#!/usr/bin/env python3
"""Emit swift-serialization (NewCodable) conformances for a subset of the
Petrel lexicon models, in the shape Petrel's generator would need to produce.

This is a prototype of the generator work: a struct per lexicon object with
an `extraFields` bag for unknown keys, required-field checks, and an enum per
open union dispatched on `$type` (fast path when `$type` comes first, buffered
path otherwise, `.unknown` for types the client does not know).

Usage: python3 Scripts/emit_models.py > Sources/PetrelNewCodableModels/Models.swift
"""

LEAF = {
    "String": "String", "Int": "Int", "Bool": "Bool",
    "ATURI": "ATProtocolURI", "CID": "CIDString", "Date": "ATProtocolDate",
    "DID": "DID", "Handle": "Handle", "URI": "URI", "Lang": "LanguageCodeContainer",
    "JSON": "JSONPrimitive",
}

STRUCTS = {}  # name -> (typeId or None, fields, always_type)
UNIONS = {}   # name -> [member struct names]
ORDER = []


def S(name, type_id, fields, always_type=False):
    STRUCTS[name] = (type_id, fields, always_type)
    ORDER.append(("S", name))


def U(name, members):
    UNIONS[name] = members
    ORDER.append(("U", name))


def f(json, ty, req=False):
    return (json, ty, req)


R = True

# --- shared / actor --------------------------------------------------------
S("StrongRef", "com.atproto.repo.strongRef", [f("uri", "ATURI", R), f("cid", "CID", R)])
S("SelfLabel", "com.atproto.label.defs#selfLabel", [f("val", "String", R)])
S("SelfLabels", "com.atproto.label.defs#selfLabels", [f("values", "[SelfLabel]", R)])
S("Label", "com.atproto.label.defs#label", [
    f("ver", "Int"), f("src", "DID", R), f("uri", "URI", R), f("cid", "CID"), f("val", "String", R),
    f("neg", "Bool"), f("cts", "Date", R), f("exp", "Date"), f("sig", "JSON")])
S("AssociatedChat", "app.bsky.actor.defs#profileAssociatedChat", [
    f("allowIncoming", "String", R), f("allowGroupInvites", "String")])
S("AssociatedActivitySubscription", "app.bsky.actor.defs#profileAssociatedActivitySubscription", [
    f("allowSubscriptions", "String", R)])
S("AssociatedGerm", "app.bsky.actor.defs#profileAssociatedGerm", [
    f("messageMeUrl", "URI", R), f("showButtonTo", "String", R)])
S("ProfileAssociated", "app.bsky.actor.defs#profileAssociated", [
    f("lists", "Int"), f("feedgens", "Int"), f("starterPacks", "Int"), f("labeler", "Bool"),
    f("chat", "AssociatedChat"), f("activitySubscription", "AssociatedActivitySubscription"),
    f("germ", "AssociatedGerm")])
S("ActorViewerState", "app.bsky.actor.defs#viewerState", [
    f("muted", "Bool"), f("mutedOnlyReposts", "Bool"), f("mutedOnlyQuoteposts", "Bool"),
    f("mutedByList", "JSON"), f("blockedBy", "Bool"), f("blocking", "ATURI"),
    f("blockingByList", "JSON"), f("following", "ATURI"), f("followedBy", "ATURI"),
    f("knownFollowers", "JSON"), f("activitySubscription", "JSON")])
S("VerificationView", "app.bsky.actor.defs#verificationView", [
    f("issuer", "DID", R), f("issuerDisplayName", "String"), f("issuerHandle", "Handle"),
    f("uri", "ATURI", R), f("isValid", "Bool", R), f("createdAt", "Date", R)])
S("VerificationState", "app.bsky.actor.defs#verificationState", [
    f("verifications", "[VerificationView]", R), f("verifiedStatus", "String", R),
    f("trustedVerifierStatus", "String", R)])

# --- records ---------------------------------------------------------------
S("ReplyRefRecord", "app.bsky.feed.post#replyRef", [f("root", "StrongRef", R), f("parent", "StrongRef", R)])
S("ByteSlice", "app.bsky.richtext.facet#byteSlice", [f("byteStart", "Int", R), f("byteEnd", "Int", R)])
S("FacetMention", "app.bsky.richtext.facet#mention", [f("did", "DID", R)])
S("FacetLink", "app.bsky.richtext.facet#link", [f("uri", "URI", R)])
S("FacetTag", "app.bsky.richtext.facet#tag", [f("tag", "String", R)])
U("FacetFeature", ["FacetMention", "FacetLink", "FacetTag"])
S("Facet", "app.bsky.richtext.facet", [f("index", "ByteSlice", R), f("features", "[FacetFeature]", R)])
S("AspectRatio", "app.bsky.embed.defs#aspectRatio", [f("width", "Int", R), f("height", "Int", R)])
S("CIDLink", None, [f("$link", "CID", R)])
S("Blob", "blob", [f("ref", "CIDLink", R), f("mimeType", "String", R), f("size", "Int", R)], always_type=True)
S("ImagesImage", "app.bsky.embed.images#image", [
    f("image", "Blob", R), f("alt", "String", R), f("aspectRatio", "AspectRatio")])
S("Images", "app.bsky.embed.images", [f("images", "[ImagesImage]", R)])
S("ExternalExternal", "app.bsky.embed.external#external", [
    f("uri", "URI", R), f("title", "String", R), f("description", "String", R), f("thumb", "Blob")])
S("External", "app.bsky.embed.external", [f("external", "ExternalExternal", R)])
S("RecordEmbed", "app.bsky.embed.record", [f("record", "StrongRef", R)])
S("Video", "app.bsky.embed.video", [
    f("video", "Blob", R), f("captions", "JSON"), f("alt", "String"), f("aspectRatio", "AspectRatio"),
    f("presentation", "String")])
S("GalleryImage", "app.bsky.embed.gallery#image", [
    f("image", "Blob", R), f("alt", "String", R), f("aspectRatio", "AspectRatio", R)])
U("GalleryItem", ["GalleryImage"])
S("Gallery", "app.bsky.embed.gallery", [f("items", "[GalleryItem]", R)])
U("RecordWithMediaMedia", ["Images", "Video", "External", "Gallery"])
S("RecordWithMedia", "app.bsky.embed.recordWithMedia", [
    f("record", "RecordEmbed", R), f("media", "RecordWithMediaMedia", R)])
U("PostEmbed", ["Images", "Video", "External", "RecordEmbed", "RecordWithMedia", "Gallery"])
U("PostSelfLabels", ["SelfLabels"])
S("Post", "app.bsky.feed.post", [
    f("text", "String", R), f("entities", "JSON"), f("facets", "[Facet]"), f("reply", "ReplyRefRecord"),
    f("embed", "PostEmbed"), f("langs", "[Lang]"), f("labels", "PostSelfLabels"), f("tags", "[String]"),
    f("createdAt", "Date", R)])
# Record values (PostView.record, ViewRecord.value, ...). Petrel decodes these
# through ATProtocolValueContainer + its type registry; here only the post is
# typed and every other record type is kept as `.unknown(type, JSONPrimitive)`.
U("RecordValue", ["Post"])

# --- views -----------------------------------------------------------------
S("ImagesViewImage", "app.bsky.embed.images#viewImage", [
    f("thumb", "URI", R), f("fullsize", "URI", R), f("alt", "String", R), f("aspectRatio", "AspectRatio")])
S("ImagesView", "app.bsky.embed.images#view", [f("images", "[ImagesViewImage]", R)])
S("ExternalViewExternal", "app.bsky.embed.external#viewExternal", [
    f("uri", "URI", R), f("title", "String", R), f("description", "String", R), f("thumb", "URI")])
S("ExternalView", "app.bsky.embed.external#view", [f("external", "ExternalViewExternal", R)])
S("VideoView", "app.bsky.embed.video#view", [
    f("cid", "CID", R), f("playlist", "URI", R), f("thumbnail", "URI"), f("alt", "String"),
    f("aspectRatio", "AspectRatio"), f("presentation", "String")])
S("GalleryViewImage", "app.bsky.embed.gallery#viewImage", [
    f("thumbnail", "URI", R), f("fullsize", "URI", R), f("alt", "String", R), f("aspectRatio", "AspectRatio", R)])
U("GalleryViewItem", ["GalleryViewImage"])
S("GalleryView", "app.bsky.embed.gallery#view", [f("items", "[GalleryViewItem]", R)])
S("StatusView", "app.bsky.actor.defs#statusView", [
    f("uri", "ATURI"), f("cid", "CID"), f("status", "String", R), f("record", "RecordValue", R),
    f("embed", "EmbedView"), f("labels", "[Label]"), f("expiresAt", "Date"), f("isActive", "Bool"),
    f("isDisabled", "Bool")])
S("ProfileViewBasic", "app.bsky.actor.defs#profileViewBasic", [
    f("did", "DID", R), f("handle", "Handle", R), f("displayName", "String"), f("pronouns", "String"),
    f("avatar", "URI"), f("associated", "ProfileAssociated"), f("viewer", "ActorViewerState"),
    f("labels", "[Label]"), f("createdAt", "Date"), f("verification", "VerificationState"),
    f("status", "StatusView"), f("debug", "JSON")])
S("ProfileViewDetailed", "app.bsky.actor.defs#profileViewDetailed", [
    f("did", "DID", R), f("handle", "Handle", R), f("displayName", "String"), f("description", "String"),
    f("pronouns", "String"), f("website", "URI"), f("avatar", "URI"), f("banner", "URI"),
    f("followersCount", "Int"), f("followsCount", "Int"), f("postsCount", "Int"),
    f("associated", "ProfileAssociated"), f("joinedViaStarterPack", "JSON"), f("indexedAt", "Date"),
    f("createdAt", "Date"), f("viewer", "ActorViewerState"), f("labels", "[Label]"),
    f("pinnedPost", "StrongRef"), f("verification", "VerificationState"), f("status", "StatusView"),
    f("debug", "JSON")])
S("BlockedAuthor", "app.bsky.feed.defs#blockedAuthor", [f("did", "DID", R), f("viewer", "ActorViewerState")])
S("ViewRecord", "app.bsky.embed.record#viewRecord", [
    f("uri", "ATURI", R), f("cid", "CID", R), f("author", "ProfileViewBasic", R), f("value", "RecordValue", R),
    f("labels", "[Label]"), f("replyCount", "Int"), f("repostCount", "Int"), f("likeCount", "Int"),
    f("quoteCount", "Int"), f("embeds", "[EmbedView]"), f("indexedAt", "Date", R)])
S("ViewNotFound", "app.bsky.embed.record#viewNotFound", [f("uri", "ATURI", R), f("notFound", "Bool", R)])
S("ViewBlocked", "app.bsky.embed.record#viewBlocked", [
    f("uri", "ATURI", R), f("blocked", "Bool", R), f("author", "BlockedAuthor", R)])
S("ViewDetached", "app.bsky.embed.record#viewDetached", [f("uri", "ATURI", R), f("detached", "Bool", R)])
# generatorView, listView, labelerView and starterPackViewBasic stay `.unknown`.
U("RecordViewRecord", ["ViewRecord", "ViewNotFound", "ViewBlocked", "ViewDetached"])
S("RecordView", "app.bsky.embed.record#view", [f("record", "RecordViewRecord", R)])
U("RecordWithMediaViewMedia", ["ImagesView", "VideoView", "ExternalView", "GalleryView"])
S("RecordWithMediaView", "app.bsky.embed.recordWithMedia#view", [
    f("record", "RecordView", R), f("media", "RecordWithMediaViewMedia", R)])
U("EmbedView", ["ImagesView", "VideoView", "ExternalView", "RecordView", "RecordWithMediaView", "GalleryView"])
S("FeedViewerState", "app.bsky.feed.defs#viewerState", [
    f("repost", "ATURI"), f("like", "ATURI"), f("bookmarked", "Bool"), f("threadMuted", "Bool"),
    f("replyDisabled", "Bool"), f("embeddingDisabled", "Bool"), f("pinned", "Bool")])
S("ThreadgateView", "app.bsky.feed.defs#threadgateView", [
    f("uri", "ATURI"), f("cid", "CID"), f("record", "RecordValue"), f("lists", "JSON")])
S("PostView", "app.bsky.feed.defs#postView", [
    f("uri", "ATURI", R), f("cid", "CID", R), f("author", "ProfileViewBasic", R), f("record", "RecordValue", R),
    f("embed", "EmbedView"), f("bookmarkCount", "Int"), f("replyCount", "Int"), f("repostCount", "Int"),
    f("likeCount", "Int"), f("quoteCount", "Int"), f("indexedAt", "Date", R), f("viewer", "FeedViewerState"),
    f("labels", "[Label]"), f("threadgate", "ThreadgateView"), f("debug", "JSON")])
S("NotFoundPost", "app.bsky.feed.defs#notFoundPost", [f("uri", "ATURI", R), f("notFound", "Bool", R)])
S("BlockedPost", "app.bsky.feed.defs#blockedPost", [
    f("uri", "ATURI", R), f("blocked", "Bool", R), f("author", "BlockedAuthor", R)])
U("ReplyRefPost", ["PostView", "NotFoundPost", "BlockedPost"])
S("ReplyRef", "app.bsky.feed.defs#replyRef", [
    f("root", "ReplyRefPost", R), f("parent", "ReplyRefPost", R), f("grandparentAuthor", "ProfileViewBasic")])
S("ReasonRepost", "app.bsky.feed.defs#reasonRepost", [
    f("by", "ProfileViewBasic", R), f("uri", "ATURI"), f("cid", "CID"), f("indexedAt", "Date", R)])
S("ReasonPin", "app.bsky.feed.defs#reasonPin", [])
U("FeedReason", ["ReasonRepost", "ReasonPin"])
S("FeedViewPost", "app.bsky.feed.defs#feedViewPost", [
    f("post", "PostView", R), f("reply", "ReplyRef"), f("reason", "FeedReason"), f("feedContext", "String"),
    f("reqId", "String")])
S("GetTimelineOutput", None, [f("cursor", "String"), f("feed", "[FeedViewPost]", R)])

PREFIX = "N"


def swift_type(ty):
    if ty.startswith("["):
        return "[" + swift_type(ty[1:-1]) + "]"
    if ty in LEAF:
        return LEAF[ty]
    assert ty in STRUCTS or ty in UNIONS, ty
    return PREFIX + ty


def case_name(json):
    if json == "$type":
        return "dollarType"
    if json == "$link":
        return "dollarLink"
    return json


def lower_first(s):
    return s[0].lower() + s[1:]


out = []
w = out.append
w("// GENERATED by Scripts/emit_models.py. Do not edit by hand.")
w("// swiftlint:disable all")
w("")
w("import NewCodable")
w("import Petrel")
w("")
w("@usableFromInline let nTypeKey = \"$type\"")
w("")


def emit_struct(name, type_id, fields, always_type):
    T = PREFIX + name
    w(f"public struct {T} {{")
    if type_id:
        w(f"    public static let typeIdentifier = \"{type_id}\"")
    for (j, ty, req) in fields:
        st = swift_type(ty)
        w(f"    public var {case_name(j)}: {st}{'' if req else '?'}")
    w("    public var extraFields: [(key: String, value: JSONPrimitive)]")
    w("")
    params = ", ".join(f"{case_name(j)}: {swift_type(ty)}{'' if req else '? = nil'}" for (j, ty, req) in fields)
    sep = ", " if params else ""
    w(f"    public init({params}{sep}extraFields: [(key: String, value: JSONPrimitive)] = []) {{")
    for (j, ty, req) in fields:
        w(f"        self.{case_name(j)} = {case_name(j)}")
    w("        self.extraFields = extraFields")
    w("    }")
    w("")
    # Coding fields
    w("    public enum CodingFields: JSONOptimizedCodingField {")
    for (j, ty, req) in fields:
        w(f"        case {case_name(j)}")
    w("        case dollarType")
    w("        case unknown(String)")
    w("")
    w("        @_transparent public var staticString: StaticString {")
    w("            switch self {")
    for (j, ty, req) in fields:
        w(f"            case .{case_name(j)}: \"{j}\"")
    w("            case .dollarType: \"$type\"")
    w("            case .unknown: fatalError()")
    w("            }")
    w("        }")
    w("")
    w("        public static func field(for key: UTF8Span) throws(CodingError.Decoding) -> CodingFields {")
    w("            switch UTF8SpanComparator(key) {")
    for (j, ty, req) in fields:
        w(f"            case \"{j}\": .{case_name(j)}")
    w("            case \"$type\": .dollarType")
    w("            default: .unknown(String(copying: key))")
    w("            }")
    w("        }")
    w("    }")
    w("}")
    w("")
    # Decode
    w(f"extension {T}: JSONDecodable {{")
    w(f"    public static func decode(from decoder: inout some JSONDecoderProtocol & ~Escapable) throws(CodingError.Decoding) -> {T} {{")
    w("        try decoder.decodeStruct { structDecoder throws(CodingError.Decoding) in")
    for (j, ty, req) in fields:
        w(f"            var _{case_name(j)}: {swift_type(ty)}?")
    w("            var extraFields: [(key: String, value: JSONPrimitive)] = []")
    w("            var _field: CodingFields?")
    w("            try structDecoder.decodeEachField { fieldDecoder throws(CodingError.Decoding) in")
    w("                _field = try fieldDecoder.decode(CodingFields.self)")
    w("            } andValue: { valueDecoder throws(CodingError.Decoding) in")
    w("                switch _field! {")
    for (j, ty, req) in fields:
        st = swift_type(ty)
        if req:
            w(f"                case .{case_name(j)}: _{case_name(j)} = try valueDecoder.decode({st}.self)")
        else:
            w(f"                case .{case_name(j)}: _{case_name(j)} = try valueDecoder.decode({st}?.self)")
    w("                case .dollarType: _ = try valueDecoder.decode(String.self)")
    w("                case .unknown(let key): extraFields.append((key: key, value: try valueDecoder.decodeJSONPrimitive()))")
    w("                }")
    w("            }")
    for (j, ty, req) in fields:
        if req:
            w(f"            guard let _{case_name(j)} else {{ throw CodingError.dataCorrupted(debugDescription: \"{T}: missing required field '{j}'\") }}")
    args = ", ".join(f"{case_name(j)}: _{case_name(j)}" for (j, ty, req) in fields)
    w(f"            return {T}({args}{sep}extraFields: extraFields)")
    w("        }")
    w("    }")
    w("}")
    w("")
    # Encode
    w(f"extension {T}: JSONEncodable {{")
    w("    public func encode(to encoder: inout JSONDirectEncoder) throws(CodingError.Encoding) {")
    w(f"        try _encode(to: &encoder, includeType: {'true' if always_type else 'false'})")
    w("    }")
    w("")
    w("    public func _encode(to encoder: inout JSONDirectEncoder, includeType: Bool) throws(CodingError.Encoding) {")
    w("        try encoder.encodeDictionary { d throws(CodingError.Encoding) in")
    if type_id:
        w("            if includeType { try d.encode(field: CodingFields.dollarType, value: Self.typeIdentifier) }")
    for (j, ty, req) in fields:
        c = case_name(j)
        if req:
            w(f"            try d.encode(field: CodingFields.{c}, value: self.{c})")
        else:
            w(f"            if let v = self.{c} {{ try d.encode(field: CodingFields.{c}, value: v) }}")
    w("            for (key, value) in self.extraFields { try d.encode(key: key, value: value) }")
    w("        }")
    w("    }")
    w("}")
    w("")


def emit_union(name, members):
    T = PREFIX + name
    w(f"public indirect enum {T} {{")
    for m in members:
        w(f"    case {lower_first(m)}({PREFIX + m})")
    w("    /// A `$type` this client does not model. The value keeps every key, `$type` included.")
    w("    case unknown(type: String, value: JSONPrimitive)")
    w("}")
    w("")
    w(f"extension {T}: JSONDecodable {{")
    w(f"    public static func decode(from decoder: inout some JSONDecoderProtocol & ~Escapable) throws(CodingError.Decoding) -> {T} {{")
    w("        try decoder.decodeStruct { structDecoder throws(CodingError.Decoding) in")
    w("            var typeName: String?")
    w("            var contents = structDecoder.prepareIntermediateValueStorage()")
    w("            try structDecoder.decodeEachKeyAndValue { key, valueDecoder throws(CodingError.Decoding) in")
    w("                if key == nTypeKey {")
    w("                    typeName = try valueDecoder.decode(String.self)")
    w("                    // `$type` first: stop here and decode the member from the same position.")
    w("                    return contents.isEmpty")
    w("                }")
    w("                contents.append((key: key, value: try valueDecoder.decodeJSONPrimitive()))")
    w("                return false")
    w("            }")
    w(f"            guard let typeName else {{ throw CodingError.dataCorrupted(debugDescription: \"{T}: missing $type\") }}")
    w("            if contents.isEmpty {")
    w("                return try structDecoder.withWrappingDecoder { d throws(CodingError.Decoding) in")
    w("                    try decodeMember(typeName, from: &d)")
    w("                }")
    w("            }")
    w("            // `$type` came later: replay the buffered keys.")
    w("            var d = JSONPrimitiveDecoder(keysAndValues: contents, codingPath: structDecoder.codingPath)")
    w("            return try decodeMember(typeName, from: &d)")
    w("        }")
    w("    }")
    w("")
    w(f"    static func decodeMember(_ typeName: String, from d: inout some JSONDecoderProtocol & ~Escapable) throws(CodingError.Decoding) -> {T} {{")
    w("        switch typeName {")
    for m in members:
        w(f"        case {PREFIX + m}.typeIdentifier: return .{lower_first(m)}(try {PREFIX + m}.decode(from: &d))")
    w("        default:")
    w("            let rest = try d.decodeStruct { s throws(CodingError.Decoding) in")
    w("                var pairs: [(key: String, value: JSONPrimitive)] = [(key: nTypeKey, value: .string(typeName))]")
    w("                try s.decodeEachKeyAndValue { k, v throws(CodingError.Decoding) in")
    w("                    pairs.append((key: k, value: try v.decodeJSONPrimitive()))")
    w("                    return false")
    w("                }")
    w("                return pairs")
    w("            }")
    w("            return .unknown(type: typeName, value: .dictionary(rest))")
    w("        }")
    w("    }")
    w("}")
    w("")
    w(f"extension {T}: JSONEncodable {{")
    w("    public func encode(to encoder: inout JSONDirectEncoder) throws(CodingError.Encoding) {")
    w("        switch self {")
    for m in members:
        w(f"        case .{lower_first(m)}(let v): try v._encode(to: &encoder, includeType: true)")
    w("        case .unknown(_, let value): try value.encode(to: &encoder)")
    w("        }")
    w("    }")
    w("}")
    w("")


for kind, name in ORDER:
    if kind == "S":
        emit_struct(name, *STRUCTS[name])
    else:
        emit_union(name, UNIONS[name])

print("\n".join(out))
