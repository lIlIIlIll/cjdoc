protected package cjdoc.render.codec

import std.collection.ArrayList

protected func assetMediaExtension(mediaType: String): String {
    match (mediaType) {
        case "image/png" => "png"
        case "image/jpeg" => "jpg"
        case "image/gif" => "gif"
        case "image/webp" => "webp"
        case "image/avif" => "avif"
        case _ => throw IllegalArgumentException("unsupported local asset media type '${mediaType}'")
    }
}

internal func base64Digit(value: Byte): Int64 {
    if (value >= b'A' && value <= b'Z') { return Int64(value - b'A') }
    if (value >= b'a' && value <= b'z') { return Int64(value - b'a') + 26 }
    if (value >= b'0' && value <= b'9') { return Int64(value - b'0') + 52 }
    if (value == b'+') { return 62 }
    if (value == b'/') { return 63 }
    return -1
}

protected func decodeAssetBase64(value: String): Array<Byte> {
    let encoded = value.toArray()
    if (encoded.isEmpty() || encoded.size % 4 != 0) {
        throw IllegalArgumentException("invalid local asset base64")
    }
    let decoded = ArrayList<Byte>()
    var index: Int64 = 0
    while (index < encoded.size) {
        let last = index + 4 == encoded.size
        let first = base64Digit(encoded[index])
        let second = base64Digit(encoded[index + 1])
        if (first < 0 || second < 0) { throw IllegalArgumentException("invalid local asset base64") }
        let thirdPadding = encoded[index + 2] == b'='
        let fourthPadding = encoded[index + 3] == b'='
        if (thirdPadding) {
            if (!last || !fourthPadding || (second & 15) != 0) {
                throw IllegalArgumentException("invalid local asset base64 padding")
            }
            decoded.add(UInt8((first << 2) | (second >> 4)))
        } else {
            let third = base64Digit(encoded[index + 2])
            if (third < 0) { throw IllegalArgumentException("invalid local asset base64") }
            decoded.add(UInt8((first << 2) | (second >> 4)))
            decoded.add(UInt8(((second & 15) << 4) | (third >> 2)))
            if (fourthPadding) {
                if (!last || (third & 3) != 0) {
                    throw IllegalArgumentException("invalid local asset base64 padding")
                }
            } else {
                let fourth = base64Digit(encoded[index + 3])
                if (fourth < 0) { throw IllegalArgumentException("invalid local asset base64") }
                decoded.add(UInt8(((third & 3) << 6) | fourth))
            }
        }
        index += 4
    }
    decoded.toArray()
}

private let BASE64_ALPHABET = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"

protected func encodeAssetBase64(bytes: Array<Byte>): String {
    let out = StringBuilder()
    var index: Int64 = 0
    while (index + 3 <= bytes.size) {
        let first = Int64(bytes[index])
        let second = Int64(bytes[index + 1])
        let third = Int64(bytes[index + 2])
        for (value in [first >> 2, ((first & 3) << 4) | (second >> 4),
            ((second & 15) << 2) | (third >> 6), third & 63]) {
            out.append(BASE64_ALPHABET[value..value + 1])
        }
        index += 3
    }
    let remaining = bytes.size - index
    if (remaining == 1) {
        let first = Int64(bytes[index])
        out.append(BASE64_ALPHABET[(first >> 2)..(first >> 2) + 1])
        let second = (first & 3) << 4
        out.append(BASE64_ALPHABET[second..second + 1])
        out.append("==")
    } else if (remaining == 2) {
        let first = Int64(bytes[index])
        let second = Int64(bytes[index + 1])
        let firstIndex = first >> 2
        let secondIndex = ((first & 3) << 4) | (second >> 4)
        let thirdIndex = (second & 15) << 2
        out.append(BASE64_ALPHABET[firstIndex..firstIndex + 1])
        out.append(BASE64_ALPHABET[secondIndex..secondIndex + 1])
        out.append(BASE64_ALPHABET[thirdIndex..thirdIndex + 1])
        out.append("=")
    }
    out.toString()
}
