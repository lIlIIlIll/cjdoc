protected package cjdoc.render.codec

import oros.encoding.{base64Decode, EncodingError}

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

protected func decodeAssetBase64(value: String): Array<Byte> {
    if (value.isEmpty()) { throw IllegalArgumentException("invalid local asset base64") }
    try {
        base64Decode(value)
    } catch (_: EncodingError) {
        throw IllegalArgumentException("invalid local asset base64")
    }
}
