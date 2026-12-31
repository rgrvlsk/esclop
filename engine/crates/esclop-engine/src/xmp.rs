// SPDX-License-Identifier: GPL-3.0-or-later
//! The XMP a cropped picture may keep. An XMP packet can hold the uncropped picture in many
//! places (thumbnails, depth and gain maps, the edit history, any maker's own namespace) and in
//! many spellings, so nothing is searched for: the packet is read, the properties of [`KEPT`] are
//! written into a new one, and everything else stays behind.

use std::fmt::Write;
use std::rc::Rc;

/// What a crop keeps: a prefix, its namespace, and the properties that say who, what, when,
/// where and how, and their fields. Sizes, regions, orientation, history and rendering settings
/// describe the uncropped picture and are not here. The app has the same list for the metadata it
/// copies itself (`CropMetadata.swift`); one of its tests compares the two.
const KEPT: &str = "\
dc http://purl.org/dc/elements/1.1/ title description creator rights subject date language publisher contributor source identifier type coverage
xmp http://ns.adobe.com/xap/1.0/ CreateDate ModifyDate MetadataDate CreatorTool Rating Label Nickname
xmpRights http://ns.adobe.com/xap/1.0/rights/ Marked Owner UsageTerms WebStatement Certificate
photoshop http://ns.adobe.com/photoshop/1.0/ AuthorsPosition CaptionWriter Category City Country Credit DateCreated Headline Instructions Source State SupplementalCategories TransmissionReference Urgency
Iptc4xmpCore http://iptc.org/std/Iptc4xmpCore/1.0/xmlns/ AltTextAccessibility ExtDescrAccessibility CountryCode CreatorContactInfo IntellectualGenre Location Scene SubjectCode CiAdrCity CiAdrCtry CiAdrExtadr CiAdrPcode CiAdrRegion CiEmailWork CiTelWork CiUrlWork
Iptc4xmpExt http://iptc.org/std/Iptc4xmpExt/2008-02-29/ DigitalSourceType Event OrganisationInImageName PersonInImage
lr http://ns.adobe.com/lightroom/1.0/ hierarchicalSubject
MicrosoftPhoto http://ns.microsoft.com/photo/1.0/ Rating LastKeywordXMP
tiff http://ns.adobe.com/tiff/1.0/ Make Model Software Artist Copyright ImageDescription DateTime
aux http://ns.adobe.com/exif/1.0/aux/ Lens LensInfo LensID LensSerialNumber SerialNumber Firmware OwnerName ImageNumber FlashCompensation
exifEX http://cipa.jp/exif/1.0/ BodySerialNumber CameraOwnerName Gamma ISOSpeed LensMake LensModel LensSerialNumber LensSpecification PhotographicSensitivity RecommendedExposureIndex SensitivityType StandardOutputSensitivity
exif http://ns.adobe.com/exif/1.0/ ApertureValue BrightnessValue ColorSpace Contrast CustomRendered DateTimeDigitized DateTimeOriginal DigitalZoomRatio ExifVersion ExposureBiasValue ExposureIndex ExposureMode ExposureProgram ExposureTime FNumber FileSource Flash Fired Return Mode Function RedEyeMode FlashEnergy FlashpixVersion FocalLength FocalLengthIn35mmFilm FocalPlaneResolutionUnit FocalPlaneXResolution FocalPlaneYResolution GainControl ISOSpeedRatings LightSource MaxApertureValue MeteringMode OffsetTime OffsetTimeDigitized OffsetTimeOriginal Saturation SceneCaptureType SceneType SensingMethod Sharpness ShutterSpeedValue SpectralSensitivity SubjectDistance SubjectDistanceRange SubsecTime SubsecTimeDigitized SubsecTimeOriginal UserComment WhiteBalance GPSAltitude GPSAltitudeRef GPSAreaInformation GPSDOP GPSDateStamp GPSDestBearing GPSDestBearingRef GPSDestDistance GPSDestDistanceRef GPSDestLatitude GPSDestLongitude GPSDifferential GPSHPositioningError GPSImgDirection GPSImgDirectionRef GPSLatitude GPSLatitudeRef GPSLongitude GPSLongitudeRef GPSMapDatum GPSMeasureMode GPSProcessingMethod GPSSatellites GPSSpeed GPSSpeedRef GPSStatus GPSTimeStamp GPSTrack GPSTrackRef GPSVersionID
";

const RDF: &str = "http://www.w3.org/1999/02/22-rdf-syntax-ns#";
const XML: &str = "http://www.w3.org/XML/1998/namespace";
/// XMP is a few levels deep and declares a few dozen prefixes.
const MAX_DEPTH: usize = 64;
const MAX_PREFIXES: usize = 256;

/// A new packet with the properties of `xmp` a cropped picture may keep. None when none is left,
/// and for a packet this cannot read: not UTF-8, not well formed, or with a document type.
pub fn for_crop(xmp: &[u8]) -> Option<Vec<u8>> {
    let root = parse(std::str::from_utf8(xmp).ok()?)?;
    let rdf = if root.is(RDF, "RDF") { &root } else { root.children.iter().find(|n| n.is(RDF, "RDF"))? };
    let mut seen: Vec<Name> = Vec::new();
    let mut body = String::new();
    for description in rdf.children.iter().filter(|n| n.is(RDF, "Description")) {
        for (space, name, value) in &description.attributes {
            if let Some(known) = known(space, name)
                && !value.trim().is_empty()
                && !holds_picture(value.as_bytes())
                && !seen.contains(&known)
            {
                seen.push(known);
                element(&mut body, known, value);
            }
        }
        for node in &description.children {
            if let Some(known) = known(&node.space, &node.name)
                && !seen.contains(&known)
                && write_property(&mut body, known, node)
            {
                seen.push(known);
            }
        }
    }
    if body.is_empty() {
        return None;
    }
    let mut out = String::from(
        "<?xpacket begin=\"\u{FEFF}\" id=\"W5M0MpCehiHzreSzNTczkc9d\"?><x:xmpmeta xmlns:x=\"adobe:ns:meta/\">",
    );
    let _ = write!(out, "<rdf:RDF xmlns:rdf=\"{RDF}\"><rdf:Description rdf:about=\"\"");
    for line in KEPT.lines() {
        let mut words = line.split(' ');
        let (prefix, space) = (words.next()?, words.next()?);
        if body.contains(&format!("<{prefix}:")) {
            let _ = write!(out, " xmlns:{prefix}=\"{space}\"");
        }
    }
    let _ = write!(out, ">{body}</rdf:Description></rdf:RDF></x:xmpmeta><?xpacket end=\"w\"?>");
    Some(out.into_bytes())
}

/// Whether a text (also UTF-16) is, or has in it, a picture written as base64 or hex. Known
/// properties are texts to read, but some tool may use a comment as a place for data. Told by how
/// a JPEG, PNG, WebP, GIF, HEIC, AVIF or TIFF starts, so of any length; the app has the same rule.
pub fn holds_picture(text: &[u8]) -> bool {
    if is_encoded(text) {
        return true;
    }
    let text: Vec<u8> = text.iter().copied().filter(|b| *b != 0 && !b.is_ascii_whitespace()).collect();
    let has = |start: &str| text.windows(start.len()).any(|w| w.eq_ignore_ascii_case(start.as_bytes()));
    PICTURE_STARTS.iter().any(|start| text.windows(start.len()).any(|w| w == start.as_bytes()))
        || HEX_STARTS.into_iter().any(has)
}

/// Whether a text is, or has in it, encoded data of any kind: 80 letters and digits or more in
/// pieces that are no words (160 in a link, or 64 in one), or 128 characters without a space. That holds no
/// picture's 60 bytes; a longer list of numbers or checksums goes with it. The app has the same rule.
fn is_encoded(text: &[u8]) -> bool {
    let text: Vec<u8> = text.iter().copied().filter(|b| *b != 0).collect();
    let mut run = 0;
    for word in text.split(|b| b.is_ascii_whitespace() || matches!(b, b',' | b';')) {
        let is_link = word.len() <= 1024 && [&b"http://"[..], b"https://"].iter().any(|s| word.starts_with(s));
        if !is_link && word.len() >= 128 && word.is_ascii() {
            return true;
        }
        run = if is_link { 0 } else { run };
        let mut at = 0;
        while let Some(&byte) = word.get(at) {
            let length = word[at..].iter().take_while(|b| b.is_ascii_alphanumeric()).count();
            let piece = &word[at..at + length];
            if is_code(piece) {
                run += length;
            } else if length > 3 || !byte.is_ascii() {
                run = 0;
            }
            if run >= if is_link { 160 } else { 80 } || is_link && length >= 64 {
                return true;
            }
            // In a link, %C3 is a letter.
            at += if is_link && byte == b'%' { 3 } else { length.max(1) };
        }
        run = if is_link { 0 } else { run };
    }
    false
}

/// Whether letters and digits look like a piece of base64, hex or a list of numbers.
fn is_code(piece: &[u8]) -> bool {
    let any = |of: fn(&u8) -> bool| piece.iter().any(of);
    let lower = any(u8::is_ascii_lowercase);
    // "aQ" or "QaQ", not "GoldenHour".
    let mixed = || {
        (1..piece.len()).any(|i| {
            piece[i].is_ascii_uppercase() && piece[i + 1..].iter().take_while(|b| b.is_ascii_lowercase()).count() < 2
        })
    };
    !piece.is_empty()
        && (piece.len() >= 64
            || piece.len() >= 16 && !lower
            || piece.len() <= 4 && piece.iter().all(u8::is_ascii_hexdigit)
            || any(u8::is_ascii_digit)
            || lower && mixed()
            || piece.windows(4).any(|w| w.iter().all(|b| *b == w[0])))
}

/// In base64, also the one for web addresses.
const PICTURE_STARTS: [&str; 8] = ["/9j/", "_9j_", "iVBORw0KGgo", "UklGR", "R0lGOD", "Z0eXB", "SUkqA", "TU0AK"];
const HEX_STARTS: [&str; 8] =
    ["data:image/", "ffd8ff", "89504e470d0a", "52494646", "47494638", "66747970", "49492a00", "4d4d002a"];

/// What an XMP packet may have that says no more than how to show the picture: a namespace and its
/// properties. Those of gain maps, whose values are numbers, a kind of data or a type.
const TECHNICAL: &str = "\
http://ns.adobe.com/tiff/1.0/ Orientation XResolution YResolution ResolutionUnit Compression PhotometricInterpretation TileWidth TileLength PrimaryChromaticities WhitePoint TransferFunction BitsPerSample SamplesPerPixel PlanarConfiguration
http://ns.adobe.com/exif/1.0/ ColorSpace PixelXDimension PixelYDimension ExifVersion FlashpixVersion FlashPixVersion ComponentsConfiguration Gamma CompressedBitsPerPixel
http://cipa.jp/exif/1.0/ Gamma
http://ns.adobe.com/hdr-gain-map/1.0/ Version BaseRenditionIsHDR HDRCapacityMin HDRCapacityMax GainMapMin GainMapMax Gamma OffsetSDR OffsetHDR
http://ns.apple.com/HDRGainMap/1.0/ HDRGainMapVersion HDRGainMapHeadroom
http://ns.apple.com/pixeldatainfo/1.0/ AuxiliaryImageType NativeFormat StoredFormat
http://ns.google.com/photos/1.0/container/ Version Directory Item
http://ns.google.com/photos/1.0/container/item/ Semantic Mime Length Padding
";

/// Whether an XMP packet says more than how to show the picture: an allowlist by namespace, for a
/// prefix can be any. So is one that cannot be read.
pub fn is_private(xmp: &[u8]) -> bool {
    let Ok(text) = std::str::from_utf8(xmp) else { return true };
    if text.trim_matches(|c: char| c.is_ascii_whitespace() || matches!(c, '\0' | '\u{FEFF}')).is_empty() {
        return false;
    }
    // A comment, or an instruction other than the packet's own, is in no element.
    let notes = text.matches("<!--").count() + text.matches("<?").count() - text.matches("<?xpacket ").count();
    notes > 0 || parse(text).is_none_or(|root| !is_technical(&root))
}

fn is_technical(node: &Node) -> bool {
    let known = |space: &str, name: &str| {
        TECHNICAL.lines().any(|line| {
            let mut words = line.split(' ');
            words.next() == Some(space) && words.any(|w| w == name)
        })
    };
    let plain = |value: &str| value.len() <= 48 && !value.trim_ascii().contains(|c: char| c.is_ascii_whitespace());
    let frame = node.is("adobe:ns:meta/", "xmpmeta")
        || ["RDF", "Description", "Alt", "Bag", "Seq", "li"].into_iter().any(|name| node.is(RDF, name));
    (frame || known(&node.space, &node.name))
        && plain(&node.text)
        && node.attributes.iter().all(|(space, name, value)| match &**space {
            // The program that wrote it, as it names itself.
            "adobe:ns:meta/" => name == "xmptk" && value.len() <= 128 && !holds_picture(value.as_bytes()),
            RDF => name == "parseType" || name == "about" && value.is_empty(),
            space => known(space, name) && plain(value),
        })
        && node.children.iter().all(is_technical)
}

/// A prefix and a property of [`KEPT`].
type Name = (&'static str, &'static str);

fn known(space: &str, name: &str) -> Option<Name> {
    KEPT.lines().find_map(|line| {
        let mut words = line.split(' ');
        let prefix = words.next()?;
        (words.next()? == space).then(|| words.find(|w| *w == name)).flatten().map(|name| (prefix, name))
    })
}

/// Writes a property that is a text, a list of texts or a set of known fields. Returns false,
/// having written nothing, when it has none of those.
fn write_property(out: &mut String, name: Name, node: &Node) -> bool {
    let start = out.len();
    let _ = write!(out, "<{}:{}", name.0, name.1);
    let open = out.len();
    if let Some(text) = node.text() {
        let _ = write!(out, ">{}", escaped(text));
    } else if let [list] = &node.children[..]
        && let Some(kind) = ["Alt", "Bag", "Seq"].into_iter().find(|k| list.is(RDF, k))
    {
        for item in list.children.iter().filter(|n| n.is(RDF, "li")) {
            let Some(text) = item.text() else { continue };
            let _ = if out.len() == open { write!(out, "><rdf:{kind}>") } else { Ok(()) };
            let language = item.attributes.iter().find(|a| &*a.0 == XML && a.1 == "lang").map(|a| a.2.as_str());
            let _ = match language.filter(|l| is_language(l)) {
                Some(l) => write!(out, "<rdf:li xml:lang=\"{l}\">{}</rdf:li>", escaped(text)),
                None => write!(out, "<rdf:li>{}</rdf:li>", escaped(text)),
            };
        }
        let _ = if out.len() > open { write!(out, "</rdf:{kind}>") } else { Ok(()) };
    } else {
        // The fields are the property's own (rdf:parseType="Resource"), or in a description.
        let fields = match &node.children[..] {
            [only] if only.is(RDF, "Description") => only,
            _ => node,
        };
        let texts = fields
            .attributes
            .iter()
            .map(|(space, name, value)| (space, name, Some(value.as_str()).filter(|v| !holds_picture(v.as_bytes()))));
        let elements = fields.children.iter().map(|n| (&n.space, &n.name, n.text()));
        let mut seen = Vec::new();
        for (space, name, text) in texts.chain(elements) {
            if let (Some(known), Some(text)) = (known(space, name), text)
                && !seen.contains(&known)
            {
                let _ = if out.len() == open { write!(out, " rdf:parseType=\"Resource\">") } else { Ok(()) };
                seen.push(known);
                element(out, known, text);
            }
        }
    }
    if out.len() == open {
        out.truncate(start);
        return false;
    }
    let _ = write!(out, "</{}:{}>", name.0, name.1);
    true
}

fn element(out: &mut String, (prefix, name): Name, text: &str) {
    let _ = write!(out, "<{prefix}:{name}>{}</{prefix}:{name}>", escaped(text));
}

fn escaped(text: &str) -> String {
    text.replace('&', "&amp;").replace('<', "&lt;").replace('>', "&gt;").replace('\r', "&#xD;")
}

fn is_language(tag: &str) -> bool {
    (1..=35).contains(&tag.len()) && tag.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-')
}

// MARK: Reading

#[derive(Debug, Default)]
struct Node {
    space: Rc<str>,
    name: String,
    /// Namespace, name and value; without the namespace declarations.
    attributes: Vec<(Rc<str>, String, String)>,
    children: Vec<Node>,
    text: String,
}

impl Node {
    fn is(&self, space: &str, name: &str) -> bool {
        &*self.space == space && self.name == name
    }

    /// The value of a property or list item that is a plain text or a link, if it is neither empty
    /// nor a picture.
    fn text(&self) -> Option<&str> {
        let plain = self.attributes.iter().all(|a| &*a.0 == XML || (&*a.0 == RDF && a.1 == "resource"));
        if !plain || !self.children.is_empty() {
            return None;
        }
        let link = self.attributes.iter().find(|a| &*a.0 == RDF).map(|a| a.2.as_str());
        Some(link.unwrap_or(&self.text)).filter(|t| !t.trim().is_empty() && !holds_picture(t.as_bytes()))
    }
}

/// The root element of a well-formed document: elements, attributes, namespaces, character data
/// and references. None for anything else, a document type (and so entities of its own) included.
fn parse(text: &str) -> Option<Node> {
    let mut rest = text.trim_start_matches('\u{FEFF}');
    let mut prefixes: Vec<(&str, Rc<str>)> = vec![("xml", XML.into())];
    // The open elements, each with its name as written and the number of prefixes outside it.
    let mut open: Vec<(Node, &str, usize)> = Vec::new();
    let mut root = None;
    while !rest.is_empty() {
        let Some(tag) = rest.strip_prefix('<') else {
            let end = rest.find('<').unwrap_or(rest.len());
            let data = unescaped(&rest[..end])?;
            rest = &rest[end..];
            match open.last_mut() {
                Some((node, ..)) => node.text.push_str(&data),
                // Padding after the packet, which some writers fill with NUL.
                None if data.chars().all(|c| c.is_ascii_whitespace() || c == '\0') => {}
                None => return None,
            }
            continue;
        };
        let after = |body: &'_ str, end: &str| body.find(end).map(|at| at + end.len());
        if let Some(body) = tag.strip_prefix('?') {
            rest = &body[after(body, "?>")?..];
        } else if let Some(body) = tag.strip_prefix("!--") {
            rest = &body[after(body, "-->")?..];
        } else if let Some(body) = tag.strip_prefix("![CDATA[") {
            let end = after(body, "]]>")?;
            open.last_mut()?.0.text.push_str(&body[..end - 3]);
            rest = &body[end..];
        } else if let Some(body) = tag.strip_prefix('/') {
            let end = body.find('>')?;
            let (node, name, outside) = open.pop()?;
            if body[..end].trim_ascii_end() != name {
                return None;
            }
            prefixes.truncate(outside);
            rest = &body[end + 1..];
            close(node, &mut open, &mut root)?;
        } else {
            let outside = prefixes.len();
            let (name, attributes, empty, after) = start_tag(tag)?;
            rest = after;
            for (name, value) in &attributes {
                match name.split_once(':') {
                    None if *name == "xmlns" => prefixes.push(("", value.as_str().into())),
                    Some(("xmlns", prefix)) => prefixes.push((prefix, value.as_str().into())),
                    _ => {}
                }
            }
            if open.len() >= MAX_DEPTH || prefixes.len() > MAX_PREFIXES {
                return None;
            }
            let space = |prefix: &str| prefixes.iter().rev().find(|p| p.0 == prefix).map(|p| p.1.clone());
            let (prefix, local) = name.split_once(':').unwrap_or(("", name));
            let mut node = Node {
                space: if prefix.is_empty() { space("").unwrap_or_default() } else { space(prefix)? },
                name: local.into(),
                ..Default::default()
            };
            for (name, value) in attributes {
                match name.split_once(':') {
                    Some(("xmlns", _)) => {}
                    Some((prefix, local)) => node.attributes.push((space(prefix)?, local.into(), value)),
                    None if name == "xmlns" => {}
                    None => node.attributes.push((Rc::default(), name.into(), value)),
                }
            }
            if empty {
                prefixes.truncate(outside);
                close(node, &mut open, &mut root)?;
            } else {
                open.push((node, name, outside));
            }
        }
    }
    if open.is_empty() { root } else { None }
}

/// Hands a finished element to the one around it, or makes it the root, of which there is one.
fn close(node: Node, open: &mut [(Node, &str, usize)], root: &mut Option<Node>) -> Option<()> {
    match open.last_mut() {
        Some((parent, ..)) => parent.children.push(node),
        None if root.is_none() => *root = Some(node),
        None => return None,
    }
    Some(())
}

/// The name, the attributes, whether it is also the end tag, and what follows the start tag
/// whose text after `<` is `tag`.
#[allow(clippy::type_complexity)]
fn start_tag(tag: &str) -> Option<(&str, Vec<(&str, String)>, bool, &str)> {
    fn name(text: &str) -> Option<(&str, &str)> {
        let end = text.find(|c: char| c.is_ascii_whitespace() || "/>=<\"'&".contains(c))?;
        (end > 0).then(|| text.split_at(end))
    }
    let (element, mut rest) = name(tag)?;
    let mut attributes = Vec::new();
    loop {
        let trimmed = rest.trim_ascii_start();
        if let Some(after) = trimmed.strip_prefix("/>") {
            return Some((element, attributes, true, after));
        }
        if let Some(after) = trimmed.strip_prefix('>') {
            return Some((element, attributes, false, after));
        }
        let (key, after) = name(trimmed)?;
        let value = after.trim_ascii_start().strip_prefix('=')?.trim_ascii_start();
        let quote = value.chars().next().filter(|c| matches!(c, '"' | '\''))?;
        let (value, after) = value[1..].split_once(quote)?;
        if value.contains('<') {
            return None;
        }
        attributes.push((key, unescaped(value)?));
        rest = after;
    }
}

/// `text` with its references resolved; None for one XML does not define.
fn unescaped(text: &str) -> Option<String> {
    let mut parts = text.split('&');
    let mut out = String::from(parts.next()?);
    for part in parts {
        let (reference, after) = part.split_once(';')?;
        out.push(match reference {
            "amp" => '&',
            "lt" => '<',
            "gt" => '>',
            "quot" => '"',
            "apos" => '\'',
            _ => {
                let number = reference.strip_prefix('#')?;
                let code = match number.strip_prefix('x') {
                    Some(hex) => u32::from_str_radix(hex, 16).ok()?,
                    None => number.parse().ok()?,
                };
                char::from_u32(code).filter(|c| *c >= ' ' || matches!(c, '\t' | '\n' | '\r'))?
            }
        });
        out.push_str(after);
    }
    Some(out)
}

#[cfg(test)]
mod tests {
    use super::*;

    /// A packet with a prefix of its own for each namespace, `attributes` on its description and
    /// `properties` in it.
    fn packet(attributes: &str, properties: &str) -> String {
        format!(
            "<?xpacket begin=\"\u{FEFF}\" id=\"W5M0MpCehiHzreSzNTczkc9d\"?>\n<x:xmpmeta xmlns:x=\"adobe:ns:meta/\">\
             <r:RDF xmlns:r=\"{RDF}\"><r:Description r:about=\"\" xmlns:d=\"http://purl.org/dc/elements/1.1/\" \
             xmlns:a=\"http://ns.adobe.com/xap/1.0/\" xmlns:g=\"http://ns.adobe.com/xap/1.0/g/img/\" \
             xmlns:dc=\"http://example.com/not-dublin-core/\" xmlns:i=\"http://iptc.org/std/Iptc4xmpCore/1.0/xmlns/\" \
             {attributes}>{properties}</r:Description></r:RDF></x:xmpmeta>\n<?xpacket end=\"w\"?>\n\0"
        )
    }

    fn kept(attributes: &str, properties: &str) -> Option<String> {
        for_crop(packet(attributes, properties).as_bytes()).map(|x| String::from_utf8(x).unwrap())
    }

    #[test]
    fn known_properties_are_kept_in_every_spelling() {
        let out = kept(
            "a:Rating='4' d:format=\"image/jpeg\"",
            "<d:title><r:Alt><r:li xml:lang=\"x-default\">Posta &amp; sol</r:li><r:li xml:lang=\"ca\"><![CDATA[A <b> & c]]></r:li></r:Alt></d:title>\
             <d:subject><r:Bag><r:li>mar</r:li><r:li>s&#xF3;l</r:li><r:li/></r:Bag></d:subject><!-- <d:rights>no</d:rights> -->\
             <a:Rating>5</a:Rating><i:CreatorContactInfo r:parseType=\"Resource\"><i:CiEmailWork>a@example.com</i:CiEmailWork>\
             <i:Unknown>no</i:Unknown></i:CreatorContactInfo><d:source r:resource=\"https://example.com/?a=1&amp;b=2\"/>",
        )
        .unwrap();
        for part in [
            "<dc:title><rdf:Alt><rdf:li xml:lang=\"x-default\">Posta &amp; sol</rdf:li><rdf:li xml:lang=\"ca\">A &lt;b&gt; &amp; c</rdf:li></rdf:Alt></dc:title>",
            "<dc:subject><rdf:Bag><rdf:li>mar</rdf:li><rdf:li>sól</rdf:li></rdf:Bag></dc:subject>",
            "<xmp:Rating>4</xmp:Rating>",
            "<Iptc4xmpCore:CreatorContactInfo rdf:parseType=\"Resource\"><Iptc4xmpCore:CiEmailWork>a@example.com</Iptc4xmpCore:CiEmailWork></Iptc4xmpCore:CreatorContactInfo>",
            "<dc:source>https://example.com/?a=1&amp;b=2</dc:source>",
            "xmlns:dc=\"http://purl.org/dc/elements/1.1/\"",
        ] {
            assert!(out.contains(part), "{part} in {out}");
        }
        for part in ["Rating>5", "rights", "image/jpeg", "no<", "xmlns:tiff"] {
            assert!(!out.contains(part), "{part} in {out}");
        }
        assert_eq!(for_crop(out.as_bytes()).unwrap(), out.as_bytes(), "nothing more to remove");
    }

    #[test]
    fn nothing_else_is_kept_however_it_is_written() {
        // Each hides PICTURE; the first property, a title, stays unless the packet is unreadable.
        for (attributes, properties) in [
            ("g:image='PICTURE'", ""),
            ("a:Thumbnails='PICTURE'", ""),
            ("dc:title='PICTURE'", ""),
            ("Title='PICTURE'", "<title>PICTURE</title>"),
            (
                "",
                "<a:Thumbnails><r:Alt><r:li r:parseType='Resource'><g:image>PICTURE</g:image></r:li></r:Alt></a:Thumbnails>",
            ),
            (
                "",
                "<a:thumbnails>PICTURE</a:thumbnails><A:Rating xmlns:A='http://ns.adobe.com/XAP/1.0/'>PICTURE</A:Rating>",
            ),
            ("", "<g:image><![CDATA[PICTURE]]></g:image><g:image>&#80;ICTURE PICTURE</g:image>"),
            ("", "<dc:title>PICTURE</dc:title><!-- PICTURE --><?note PICTURE?>PICTURE"),
            // In a known property's text
            ("d:source='data:image/webp;base64,PICTURE'", "<d:rights>/9 j/PICTURE</d:rights>"),
            (
                "",
                "<d:creator><r:Seq><r:li>iVBORw0\nKGgoPICTURE</r:li></r:Seq></d:creator><d:rights>FFD8 ffe0 PICTURE</d:rights>",
            ),
            (
                "",
                "<i:CreatorContactInfo i:CiAdrCity='/9j/PICTURE'><i:CiUrlWork>UklGRPICTURE</i:CiUrlWork></i:CreatorContactInfo>",
            ),
            // In a known property, but not as its text
            ("", "<d:rights g:image='PICTURE'>x</d:rights><d:creator><g:image>PICTURE</g:image></d:creator>"),
            ("", "<d:rights><r:Alt><r:li xml:lang='x PICTURE'>x</r:li></r:Alt></d:rights>"),
            (
                "",
                "<d:rights><r:Alt><r:li g:image='PICTURE'>x</r:li><r:li><g:image>PICTURE</g:image></r:li></r:Alt></d:rights>",
            ),
            ("", "<d:rights><r:Description><r:value>x</r:value><g:image>PICTURE</g:image></r:Description></d:rights>"),
            (
                "",
                "<i:CreatorContactInfo g:image='PICTURE'><i:CiAdrCity><g:image>PICTURE</g:image></i:CiAdrCity></i:CreatorContactInfo>",
            ),
        ] {
            let out = kept(attributes, &format!("<d:title>Sea</d:title>{properties}")).unwrap();
            assert!(out.contains("<dc:title>Sea</dc:title>"), "{out}");
            assert!(!out.contains("PICTURE"), "{out}");
        }
        assert_eq!(kept("g:image='x'", ""), None);
    }

    /// The app's test has the same lists.
    #[test]
    fn encoded_data_of_any_kind_is_no_text() {
        let line = "Qk02AAAAAAAAADYAAAAoAAAAIAAAABIAAAABABgAAAAAAMAGAAATCwAAEwsAAAAAAAAAAAAAGRnmGRnmGRnm";
        let hex = "42 4d 36 00 00 00 00 00 36 00 00 00 28 00 00 00 20 00 00 00 12 00 00 00 01 00 18 00 00 00 00 00 c0 06 19 e6 19 e6 19 e6";
        let spaced = |n: usize| line.as_bytes().chunks(n).map(|c| std::str::from_utf8(c).unwrap()).collect::<Vec<_>>();
        for text in [
            line.to_string(),
            format!("Preview: {line}"),
            format!("Vista prèvia:{line}"),
            format!("プレビュー：{line}"),
            format!("[{}]", spaced(9).join("/")),
            spaced(40).join("\n"),
            spaced(20).join(" "),
            hex.to_string(),
            hex.replace(' ', ", "),
            hex.replace(' ', ""),
            "\\x42\\x4d\\x36".repeat(12),
            format!("https://example.com/{line}"),
        ] {
            assert!(holds_picture(text.as_bytes()), "{text}");
        }
        for text in [
            "Harbour wall at dusk, seen from the old customs house. Photographed 2026-01-02 03:04:05 +0100.",
            "Donaudampfschifffahrtsgesellschaftskapitän Rechtsschutzversicherungsgesellschaften",
            "https://creativecommons.org/licenses/by-nc-sa/4.0/deed.ca?utm_source=lesclop&ref=caption",
            "3F2504E0-4F89-11D3-9A0C-0305E82C3301",
            "IMG_2026_0102_030405_Barcelona_Port-Vell_edited-3.jpg",
            "https://example.com/2026/01/02/the-harbour-wall-at-dusk-as-seen-from-the-old-customs-house-and-why-it-was-never-finished",
            "https://ca.wikipedia.org/wiki/%E6%B8%AF%E3%81%AE%E5%A3%81%E3%81%AE%E5%A4%95%E6%9A%AE%E3%82%8C%E3%81%AE%E9%A2%A8%E6%99%AF",
            "#BarcelonaHarbour #SunsetLovers #TravelPhotography #StreetPhotography #GoldenHour #OldTownWalks",
            "41.38, 2.17; 12 31 2026 10 20 30; ISO 100 f/2.8 1/250 s 35 mm",
            "NASA ESA CSA STSCI WEBB HUBBLE CHANDRA SPITZER KEPLER TESS CASSINI HUYGENS GALILEO",
            "港の壁の夕暮れ、古い税関から見た風景。写真は二〇二六年一月二日に撮影されました。港の壁の夕暮れ、古い税関から見た風景。",
        ] {
            assert!(!holds_picture(text.as_bytes()), "{text}");
        }
    }

    #[test]
    fn only_how_to_show_the_picture_is_not_private() {
        let map = "xmlns:h='http://ns.adobe.com/hdr-gain-map/1.0/' xmlns:iio='http://example.com/' h:Version='1.0'";
        let empty = "<?xpacket begin='' id='x'?><x:xmpmeta xmlns:x='adobe:ns:meta/' x:xmptk='XMP Core 6.0.0'/><?xpacket end='w'?>";
        for (name, xmp, private) in [
            ("a gain map", packet(map, "<h:GainMapMax><r:Seq><r:li>2.5</r:li></r:Seq></h:GainMapMax>"), false),
            ("no properties", packet("", ""), false),
            ("no description", empty.into(), false),
            ("padding", " \n\0".into(), false),
            ("a title", packet("", "<d:title>Sea</d:title>"), true),
            ("another namespace with ImageIO's prefix", packet(map, "<iio:hasXMP>Someone</iio:hasXMP>"), true),
            ("a gain map's namespace, another name", packet(map, "<h:Owner>Someone</h:Owner>"), true),
            ("a text in a gain map's property", packet(map, "<h:Gamma>taken by someone</h:Gamma>"), true),
            ("a comment", packet(map, "<!-- Someone -->"), true),
            ("not XML", "Someone".into(), true),
        ] {
            assert_eq!(is_private(xmp.as_bytes()), private, "{name}");
        }
        assert!(is_private(b"\xFF\xFE<\0"));
    }

    #[test]
    fn what_cannot_be_read_is_dropped() {
        let good = packet("", "<d:title>Sea</d:title>");
        assert!(for_crop(good.as_bytes()).is_some());
        let wide: Vec<u8> = good.encode_utf16().flat_map(u16::to_le_bytes).collect();
        assert_eq!(for_crop(&wide), None);
        let deep = format!("{}{}", "<d:title>".repeat(100_000), "</d:title>".repeat(100_000));
        for bad in [
            packet("", "<d:title>&own;</d:title>"),
            packet("", "<d:title>&#0;</d:title>"),
            packet("", "<d:title>Sea</d:rights>"),
            packet("", "<q:title>Sea</q:title>"),
            packet("d:title='a<b'", ""),
            packet("d:title=Sea", ""),
            packet("", &deep),
            format!("<!DOCTYPE x [<!ENTITY own 'Sea'>]>{good}"),
            format!("{good}{good}"),
            format!("Sea{good}"),
            String::new(),
        ] {
            assert_eq!(for_crop(bad.as_bytes()), None, "{}", &bad[..bad.len().min(900)]);
        }
        let end = good.find("</x:xmpmeta>").unwrap() + "</x:xmpmeta>".len();
        for cut in 0..end {
            assert_eq!(for_crop(&good.as_bytes()[..cut]), None, "cut at {cut}");
        }
    }
}
