package blue.catbird.petrel.auth.space

import blue.catbird.petrel.core.types.ATProtocolURI
import blue.catbird.petrel.core.types.CID
import blue.catbird.petrel.core.types.DID
import blue.catbird.petrel.core.types.SpaceRef
import blue.catbird.petrel.core.types.TID
import java.util.Base64

/**
 * Space MAC profile (`atproto-space-commit` or `atproto-space-record`).
 */
enum class SpaceMacProfile(val wireName: String) {
    Commit("atproto-space-commit"),
    Record("atproto-space-record");

    val responseHeaderName: String get() = wireName

    companion object {
        fun parse(raw: String): SpaceMacProfile = when (raw) {
            Commit.wireName -> Commit
            Record.wireName -> Record
            else -> throw SpaceException.InvalidAcceptSignature("unsupported MAC profile '$raw'")
        }
    }
}

data class AcceptSignatureRequest(
    val profile: SpaceMacProfile,
    val keyId: String,
)

data class NamedMacRequest(
    val label: String,
    val request: AcceptSignatureRequest,
    val signatureParams: String,
) {
    val keyId: String get() = request.keyId

    fun signRecord(sharedSecret: ByteArray, uri: ATProtocolURI, cid: CID): SpaceMacHeaders {
        if (request.profile != SpaceMacProfile.Record) {
            throw SpaceException.InvalidMacHeader("record MAC was not requested")
        }
        return SpaceMacHeader.signRecordMac(
            sharedSecret = sharedSecret,
            recordUri = uri,
            cid = cid,
            keyIdDidKey = keyId,
            label = label,
            signatureParams = signatureParams,
        )
    }

    fun signCommit(
        sharedSecret: ByteArray,
        space: SpaceRef,
        repo: DID,
        rev: TID,
        data: ByteArray,
    ): SpaceMacHeaders {
        if (request.profile != SpaceMacProfile.Commit) {
            throw SpaceException.InvalidMacHeader("commit MAC was not requested")
        }
        return SpaceMacHeader.signCommitMac(
            sharedSecret = sharedSecret,
            space = space,
            repo = repo,
            rev = rev,
            data = data,
            keyIdDidKey = keyId,
            label = label,
            signatureParams = signatureParams,
        )
    }
}

data class SpaceMacHeaders(
    val coveredHeader: String,
    val signatureInput: String,
    val signature: String,
    val mac: ByteArray,
) {
    override fun equals(other: Any?): Boolean =
        this === other || (
            other is SpaceMacHeaders &&
                coveredHeader == other.coveredHeader &&
                signatureInput == other.signatureInput &&
                signature == other.signature &&
                mac.contentEquals(other.mac)
            )

    override fun hashCode(): Int {
        var r = coveredHeader.hashCode()
        r = 31 * r + signatureInput.hashCode()
        r = 31 * r + signature.hashCode()
        r = 31 * r + mac.contentHashCode()
        return r
    }
}

data class VerifiedCommitMac(
    val ver: Long,
    val repo: DID,
    val space: SpaceRef,
    val rev: TID,
    val data: ByteArray,
    val keyId: String,
) {
    override fun equals(other: Any?): Boolean =
        this === other || (
            other is VerifiedCommitMac &&
                ver == other.ver &&
                repo == other.repo &&
                space == other.space &&
                rev == other.rev &&
                data.contentEquals(other.data) &&
                keyId == other.keyId
            )

    override fun hashCode(): Int {
        var r = ver.hashCode()
        r = 31 * r + repo.hashCode()
        r = 31 * r + space.hashCode()
        r = 31 * r + rev.hashCode()
        r = 31 * r + data.contentHashCode()
        r = 31 * r + keyId.hashCode()
        return r
    }
}

data class VerifiedRecordMac(
    val uri: ATProtocolURI,
    val cid: CID,
    val keyId: String,
)

/**
 * RFC 9421 / RFC 8941 Space MAC header formatting, parsing, signing, and verification
 * (`Accept-Signature`, `Atproto-Space-Commit`, `Atproto-Space-Record`, `Signature-Input`, `Signature`).
 */
object SpaceMacHeader {
    private enum class Role { AcceptSignature, ResponseSignatureInput }

    fun formatAcceptSignature(profile: SpaceMacProfile, recipientDidKey: String): String {
        SpaceMac.parseP256DidKey(recipientDidKey)
        val p = profile.wireName
        return "mac=(\"$p\";sf);keyid=\"${SpaceStructuredField.escapeString(recipientDidKey)}\";tag=\"$p\""
    }

    fun parseAcceptSignature(header: String): AcceptSignatureRequest {
        val dict = try {
            SpaceStructuredField.parseDictionary(header, SpaceStructuredField.DuplicatePolicy.Reject)
        } catch (e: SpaceException) {
            throw SpaceException.InvalidAcceptSignature(e.message ?: "invalid Accept-Signature")
        }
        val (_, profile, keyId, _) = parseMacSignatureInput(dict, expectedProfile = null, role = Role.AcceptSignature)
        return AcceptSignatureRequest(profile = profile, keyId = keyId)
    }

    fun parseAcceptSignatureForProfile(header: String, expected: SpaceMacProfile): NamedMacRequest {
        val dict = try {
            SpaceStructuredField.parseDictionary(header, SpaceStructuredField.DuplicatePolicy.Reject)
        } catch (e: SpaceException) {
            throw SpaceException.InvalidAcceptSignature(e.message ?: "invalid Accept-Signature")
        }
        val (label, profile, keyId, sigParams) = parseMacSignatureInput(
            dict = dict,
            expectedProfile = expected,
            role = Role.AcceptSignature,
        )
        return NamedMacRequest(
            label = label,
            request = AcceptSignatureRequest(profile = profile, keyId = keyId),
            signatureParams = sigParams,
        )
    }

    fun signCommitMac(
        sharedSecret: ByteArray,
        space: SpaceRef,
        repo: DID,
        rev: TID,
        data: ByteArray,
        keyIdDidKey: String,
        label: String = "mac",
        signatureParams: String? = null,
    ): SpaceMacHeaders {
        if (data.size != 32) {
            throw SpaceException.InvalidMacHeader("commit MAC data commitment must be 32 bytes")
        }
        SpaceMac.parseP256DidKey(keyIdDidKey)
        val covered = buildString {
            append("ver=1, repo=\"")
            append(SpaceStructuredField.escapeString(repo.value))
            append("\", space=\"")
            append(SpaceStructuredField.escapeString(space.value))
            append("\", rev=\"")
            append(SpaceStructuredField.escapeString(rev.value))
            append("\", data=:")
            append(Base64.getEncoder().encodeToString(data))
            append(':')
        }
        return signCommon(sharedSecret, SpaceMacProfile.Commit, covered, keyIdDidKey, label, signatureParams)
    }

    fun signRecordMac(
        sharedSecret: ByteArray,
        recordUri: ATProtocolURI,
        cid: CID,
        keyIdDidKey: String,
        label: String = "mac",
        signatureParams: String? = null,
    ): SpaceMacHeaders {
        validateSpaceRecordUri(recordUri)
        SpaceMac.parseP256DidKey(keyIdDidKey)
        val covered = "uri=\"${SpaceStructuredField.escapeString(recordUri.value)}\", " +
            "cid=\"${SpaceStructuredField.escapeString(cid.value)}\""
        return signCommon(sharedSecret, SpaceMacProfile.Record, covered, keyIdDidKey, label, signatureParams)
    }

    fun verifyCommitMac(
        sharedSecret: ByteArray,
        coveredHeader: String,
        signatureInput: String,
        signature: String,
    ): VerifiedCommitMac {
        val (_, keyId, covered) = verifyCommon(
            sharedSecret = sharedSecret,
            expectedProfile = SpaceMacProfile.Commit,
            coveredHeader = coveredHeader,
            signatureInput = signatureInput,
            signature = signature,
        )
        val ver = covered["ver"]?.asItem()?.bare?.asInt()
            ?: throw SpaceException.InvalidMacHeader("missing integer 'ver'")
        if (ver != 1L) throw SpaceException.InvalidMacHeader("unsupported commit MAC ver=$ver")

        val repoStr = covered["repo"]?.asItem()?.bare?.asStringStrict()
            ?: throw SpaceException.InvalidMacHeader("missing string 'repo'")
        val repo = try {
            DID.parse(repoStr)
        } catch (e: IllegalArgumentException) {
            throw SpaceException.InvalidDid(e.message ?: "invalid repo DID")
        }

        val spaceStr = covered["space"]?.asItem()?.bare?.asStringStrict()
            ?: throw SpaceException.InvalidMacHeader("missing string 'space'")
        val space = parseSpaceRefStrict(spaceStr)

        val revStr = covered["rev"]?.asItem()?.bare?.asStringStrict()
            ?: throw SpaceException.InvalidMacHeader("missing string 'rev'")
        val rev = try {
            TID.parse(revStr)
        } catch (e: IllegalArgumentException) {
            throw SpaceException.InvalidTid(e.message ?: "invalid rev TID")
        }

        val dataBytes = covered["data"]?.asItem()?.bare?.asBytes()
            ?: throw SpaceException.InvalidMacHeader("missing byte-seq 'data'")
        if (dataBytes.size != 32) {
            throw SpaceException.InvalidMacHeader("'data' must be 32 bytes")
        }
        return VerifiedCommitMac(ver = ver, repo = repo, space = space, rev = rev, data = dataBytes, keyId = keyId)
    }

    fun verifyRecordMac(
        sharedSecret: ByteArray,
        coveredHeader: String,
        signatureInput: String,
        signature: String,
    ): VerifiedRecordMac {
        val (_, keyId, covered) = verifyCommon(
            sharedSecret = sharedSecret,
            expectedProfile = SpaceMacProfile.Record,
            coveredHeader = coveredHeader,
            signatureInput = signatureInput,
            signature = signature,
        )
        val uriStr = covered["uri"]?.asItem()?.bare?.asStringStrict()
            ?: throw SpaceException.InvalidMacHeader("missing string 'uri'")
        if (SpaceRef.fromLegacySpaceUri(uriStr) != null) {
            throw SpaceException.LegacySpaceUriRejected(uriStr)
        }
        val uri = try {
            ATProtocolURI.parse(uriStr, ATProtocolURI.Grammar.RESTRICTED_OR_SPACE)
        } catch (e: IllegalArgumentException) {
            throw SpaceException.InvalidUri(e.message ?: "invalid record URI '$uriStr'")
        }
        validateSpaceRecordUri(uri)

        val cidStr = covered["cid"]?.asItem()?.bare?.asStringStrict()
            ?: throw SpaceException.InvalidMacHeader("missing string 'cid'")
        val cid = try {
            CID.parse(cidStr)
        } catch (e: IllegalArgumentException) {
            throw SpaceException.InvalidCid(e.message ?: "invalid CID '$cidStr'")
        }
        return VerifiedRecordMac(uri = uri, cid = cid, keyId = keyId)
    }

    internal fun validateSpaceRecordUri(uri: ATProtocolURI) {
        if (SpaceRef.fromLegacySpaceUri(uri.value) != null) {
            throw SpaceException.LegacySpaceUriRejected(uri.value)
        }
        if (!uri.value.startsWith(SpaceRef.SPACE_URI_PREFIX)) {
            throw SpaceException.InvalidUri("expected Nov 24 6-part at:space/ record URI: ${uri.value}")
        }
        val parts = uri.value.substring(SpaceRef.SPACE_URI_PREFIX.length).split('/')
        if (parts.size != 6) {
            throw SpaceException.InvalidUri("expected Nov 24 6-part at:space/ record URI: ${uri.value}")
        }
        if (!SpaceRef.isValidDID(parts[0]) ||
            !SpaceRef.isValidNSID(parts[1]) ||
            !SpaceRef.isValidRecordKey(parts[2]) ||
            !SpaceRef.isValidDID(parts[3]) ||
            !SpaceRef.isValidNSID(parts[4]) ||
            !SpaceRef.isValidRecordKey(parts[5])
        ) {
            throw SpaceException.InvalidUri("invalid Nov 24 6-part at:space/ record URI: ${uri.value}")
        }
    }

    private fun signCommon(
        sharedSecret: ByteArray,
        profile: SpaceMacProfile,
        coveredHeader: String,
        keyIdDidKey: String,
        label: String,
        existingSigParams: String?,
    ): SpaceMacHeaders {
        val p = profile.wireName
        val sigParams = existingSigParams
            ?: "(\"$p\";sf);keyid=\"${SpaceStructuredField.escapeString(keyIdDidKey)}\";tag=\"$p\""
        val signatureInput = "$label=$sigParams"
        val base = buildSignatureBase(profile, coveredHeader, sigParams)
        val mac = SpaceMac.authenticationCode(base.encodeToByteArray(), sharedSecret)
        val signature = "$label=:${Base64.getEncoder().encodeToString(mac)}:"
        return SpaceMacHeaders(
            coveredHeader = coveredHeader,
            signatureInput = signatureInput,
            signature = signature,
            mac = mac,
        )
    }

    private fun verifyCommon(
        sharedSecret: ByteArray,
        expectedProfile: SpaceMacProfile,
        coveredHeader: String,
        signatureInput: String,
        signature: String,
    ): Triple<SpaceMacProfile, String, SpaceStructuredField.Dictionary> {
        val inputDict = try {
            SpaceStructuredField.parseDictionary(signatureInput, SpaceStructuredField.DuplicatePolicy.Reject)
        } catch (e: SpaceException) {
            throw SpaceException.InvalidMacHeader(e.message ?: "invalid Signature-Input")
        }
        val (label, profile, keyId, sigParams) = parseMacSignatureInput(
            dict = inputDict,
            expectedProfile = expectedProfile,
            role = Role.ResponseSignatureInput,
        )

        val sigDict = try {
            SpaceStructuredField.parseDictionary(signature, SpaceStructuredField.DuplicatePolicy.Reject)
        } catch (e: SpaceException) {
            throw SpaceException.InvalidMacHeader(e.message ?: "invalid Signature")
        }
        val sigItem = sigDict[label]?.asItem()
            ?: throw SpaceException.InvalidMacHeader("missing '$label' in Signature")
        if (sigItem.params.isNotEmpty()) {
            throw SpaceException.InvalidMacHeader("MAC Signature member must not carry parameters")
        }
        val tag = sigItem.bare.asBytes()
            ?: throw SpaceException.InvalidMacHeader("MAC Signature must be a byte sequence")

        val covered = try {
            SpaceStructuredField.parseDictionary(coveredHeader, SpaceStructuredField.DuplicatePolicy.Reject)
        } catch (e: SpaceException) {
            throw SpaceException.InvalidMacHeader(e.message ?: "invalid covered MAC header")
        }
        val base = buildSignatureBase(profile, covered.format(), sigParams)
        SpaceMac.verify(tag, base.encodeToByteArray(), sharedSecret)
        return Triple(profile, keyId, covered)
    }

    private data class ParsedMacInput(
        val label: String,
        val profile: SpaceMacProfile,
        val keyId: String,
        val sigParams: String,
    )

    private fun parseMacSignatureInput(
        dict: SpaceStructuredField.Dictionary,
        expectedProfile: SpaceMacProfile?,
        role: Role,
    ): ParsedMacInput {
        val (label, member) = findMacMember(dict, expectedProfile)
        if (member !is SpaceStructuredField.Member.InnerList) {
            throw SpaceException.InvalidMacHeader("'$label' member must be an inner list")
        }
        if (member.items.size != 1) {
            throw SpaceException.InvalidMacHeader("'$label' inner list must have exactly 1 component")
        }
        val comp = member.items[0]
        val compName = comp.bare.asStringStrict()
            ?: throw SpaceException.InvalidMacHeader("component name must be a string")
        val profile = SpaceMacProfile.parse(compName)
        if (expectedProfile != null && profile != expectedProfile) {
            throw SpaceException.InvalidMacHeader(
                "expected MAC profile ${expectedProfile.wireName}, got ${profile.wireName}",
            )
        }
        val hasSf = comp.params.size == 1 &&
            comp.params[0].first == "sf" &&
            comp.params[0].second == SpaceStructuredField.BareItem.Bool(true)
        if (!hasSf) {
            throw SpaceException.InvalidMacHeader("MAC component must carry strictly the ;sf parameter")
        }

        var keyId: String? = null
        var tagOk = false
        for ((k, v) in member.params) {
            when (k) {
                "keyid" -> {
                    val s = v.asStringStrict() ?: throw SpaceException.InvalidMacHeader("keyid must be a string")
                    SpaceMac.parseP256DidKey(s)
                    keyId = s
                }
                "alg" -> {
                    val s = v.asStringStrict() ?: throw SpaceException.InvalidMacHeader("alg must be a string")
                    if (s != "hmac-sha256") {
                        throw SpaceException.InvalidMacHeader("unsupported MAC alg '$s'")
                    }
                }
                "tag" -> {
                    val s = v.asStringStrict() ?: throw SpaceException.InvalidMacHeader("tag must be a string")
                    if (s != profile.wireName) {
                        throw SpaceException.InvalidMacHeader("MAC tag '$s' does not match profile '${profile.wireName}'")
                    }
                    tagOk = true
                }
                "created" -> {
                    if (role != Role.ResponseSignatureInput) {
                        throw SpaceException.InvalidMacHeader("unexpected MAC parameter 'created'")
                    }
                    val ts = v.asInt() ?: throw SpaceException.InvalidMacHeader("created parameter must be an integer")
                    if (ts < 0L) throw SpaceException.InvalidMacHeader("created parameter must be non-negative")
                }
                else -> throw SpaceException.InvalidMacHeader("unexpected MAC parameter '$k'")
            }
        }
        if (!tagOk) throw SpaceException.InvalidMacHeader("missing 'tag' parameter")
        val resolvedKeyId = keyId ?: throw SpaceException.InvalidMacHeader("missing 'keyid' parameter")
        return ParsedMacInput(label = label, profile = profile, keyId = resolvedKeyId, sigParams = member.format())
    }

    private fun findMacMember(
        dict: SpaceStructuredField.Dictionary,
        expectedProfile: SpaceMacProfile?,
    ): Pair<String, SpaceStructuredField.Member> {
        if (expectedProfile == null) {
            val mem = dict["mac"] ?: throw SpaceException.InvalidMacHeader("missing 'mac' member")
            return "mac" to mem
        }
        var matched: Pair<String, SpaceStructuredField.Member>? = null
        for ((lbl, mem) in dict.entries) {
            if (mem is SpaceStructuredField.Member.InnerList &&
                mem.params.lastOrNull { it.first == "tag" }?.second?.asStringStrict() == expectedProfile.wireName
            ) {
                if (matched != null) {
                    throw SpaceException.InvalidMacHeader("multiple Signature-Input members match MAC tag")
                }
                matched = lbl to mem
            }
        }
        return matched
            ?: throw SpaceException.InvalidMacHeader("missing Signature-Input member tagged '${expectedProfile.wireName}'")
    }

    private fun buildSignatureBase(
        profile: SpaceMacProfile,
        coveredHeader: String,
        sigParams: String,
    ): String = "\"${profile.wireName}\";sf: $coveredHeader\n\"@signature-params\": $sigParams"
}
