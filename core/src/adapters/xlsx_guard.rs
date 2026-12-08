use std::fs::File;
use std::io::{Read, Seek, SeekFrom};
use std::path::Path;

use crate::errors::{Result, SpecioError};

pub const MAX_XLSX_FILE_BYTES: u64 = 100 * 1024 * 1024; // 100 MiB compressed archive cap
pub const MAX_XLSX_UNCOMPRESSED_BYTES: u64 = 256 * 1024 * 1024; // 256 MiB total uncompressed cap
pub const MAX_XLSX_DECOMPRESSION_RATIO: u64 = 100; // Guard against zip bombs (applied when compressed >= 64 KiB)
pub const MAX_XLSX_ZIP_ENTRIES: usize = 10_000;

const OLE2_MAGIC: &[u8] = &[0xD0, 0xCF, 0x11, 0xE0, 0xA1, 0xB1, 0x1A, 0xE1];
const ZIP_LOCAL_MAGIC: &[u8] = b"PK\x03\x04";
const ZIP_EMPTY_MAGIC: &[u8] = b"PK\x05\x06";
const EOCD_SIG: &[u8] = b"PK\x05\x06";
const CD_ENTRY_SIG: &[u8] = b"PK\x01\x02";

/// Inspect raw header & ZIP Central Directory of an `.xlsx` file before handing it to `calamine`.
/// Rejects encrypted/legacy OLE2 workbooks, corrupt non-ZIP files, excessive entry counts,
/// and malicious zip-bomb decompression ratios cleanly.
pub fn validate_xlsx_bytes<R: Read + Seek>(
    reader: &mut R,
    file_size: u64,
    label: &str,
) -> Result<()> {
    if file_size == 0 {
        return Err(SpecioError::ParseError(format!(
            "workbook '{label}' is empty (0 bytes)"
        )));
    }
    if file_size > MAX_XLSX_FILE_BYTES {
        return Err(SpecioError::ResourceLimit(format!(
            "workbook '{label}' ({file_size} bytes) exceeds maximum supported size ({MAX_XLSX_FILE_BYTES} bytes)"
        )));
    }

    reader
        .seek(SeekFrom::Start(0))
        .map_err(|e| SpecioError::from_io(e, label))?;
    let mut magic = [0u8; 8];
    let n = reader
        .read(&mut magic)
        .map_err(|e| SpecioError::from_io(e, label))?;
    if n < 4 {
        return Err(SpecioError::ParseError(format!(
            "workbook '{label}' is truncated or corrupt"
        )));
    }

    if n >= 8 && &magic[..8] == OLE2_MAGIC {
        return Err(SpecioError::PermissionDenied(
            "encrypted (password-protected) or legacy binary Excel (.xls) workbook detected; Specio supports unencrypted .xlsx workbooks only".into(),
        ));
    }

    if &magic[..4] != ZIP_LOCAL_MAGIC && &magic[..4] != ZIP_EMPTY_MAGIC {
        return Err(SpecioError::ParseError(format!(
            "file '{label}' is not a valid .xlsx (OOXML ZIP) workbook"
        )));
    }

    // Locate ZIP End of Central Directory (EOCD) within the last 66 KiB.
    let tail_len = file_size.min(65_557) as usize;
    let tail_start = file_size - tail_len as u64;
    reader
        .seek(SeekFrom::Start(tail_start))
        .map_err(|e| SpecioError::from_io(e, label))?;
    let mut tail = vec![0u8; tail_len];
    reader
        .read_exact(&mut tail)
        .map_err(|e| SpecioError::from_io(e, label))?;

    let eocd_pos = find_eocd(&tail).ok_or_else(|| {
        SpecioError::ParseError(format!(
            "corrupt .xlsx archive '{label}': missing ZIP central directory"
        ))
    })?;

    let cd_entries = u16::from_le_bytes([tail[eocd_pos + 10], tail[eocd_pos + 11]]) as usize;
    let cd_size = u32::from_le_bytes([
        tail[eocd_pos + 12],
        tail[eocd_pos + 13],
        tail[eocd_pos + 14],
        tail[eocd_pos + 15],
    ]) as u64;
    let cd_offset = u32::from_le_bytes([
        tail[eocd_pos + 16],
        tail[eocd_pos + 17],
        tail[eocd_pos + 18],
        tail[eocd_pos + 19],
    ]) as u64;

    if cd_entries > MAX_XLSX_ZIP_ENTRIES {
        return Err(SpecioError::ResourceLimit(format!(
            "workbook '{label}' contains too many archive entries ({cd_entries} > {MAX_XLSX_ZIP_ENTRIES})"
        )));
    }
    if cd_offset.saturating_add(cd_size) > file_size || cd_size > 16 * 1024 * 1024 {
        return Err(SpecioError::ParseError(format!(
            "corrupt .xlsx archive '{label}': invalid ZIP central directory bounds"
        )));
    }

    reader
        .seek(SeekFrom::Start(cd_offset))
        .map_err(|e| SpecioError::from_io(e, label))?;
    let mut cd = vec![0u8; cd_size as usize];
    reader
        .read_exact(&mut cd)
        .map_err(|e| SpecioError::from_io(e, label))?;

    let mut pos = 0usize;
    let mut total_uncompressed: u64 = 0;
    let mut total_compressed: u64 = 0;
    let mut parsed_entries = 0usize;

    while pos + 46 <= cd.len() {
        if &cd[pos..pos + 4] != CD_ENTRY_SIG {
            return Err(SpecioError::ParseError(format!(
                "corrupt .xlsx archive '{label}': malformed central directory header"
            )));
        }
        let comp =
            u32::from_le_bytes([cd[pos + 20], cd[pos + 21], cd[pos + 22], cd[pos + 23]]) as u64;
        let uncomp =
            u32::from_le_bytes([cd[pos + 24], cd[pos + 25], cd[pos + 26], cd[pos + 27]]) as u64;
        let name_len = u16::from_le_bytes([cd[pos + 28], cd[pos + 29]]) as usize;
        let extra_len = u16::from_le_bytes([cd[pos + 30], cd[pos + 31]]) as usize;
        let comment_len = u16::from_le_bytes([cd[pos + 32], cd[pos + 33]]) as usize;

        total_compressed = total_compressed.saturating_add(comp);
        total_uncompressed = total_uncompressed.saturating_add(uncomp);
        parsed_entries += 1;

        if parsed_entries > MAX_XLSX_ZIP_ENTRIES {
            return Err(SpecioError::ResourceLimit(format!(
                "workbook '{label}' exceeds maximum archive entry limit ({MAX_XLSX_ZIP_ENTRIES})"
            )));
        }
        if total_uncompressed > MAX_XLSX_UNCOMPRESSED_BYTES {
            return Err(SpecioError::ResourceLimit(format!(
                "workbook '{label}' uncompressed content ({total_uncompressed} bytes) exceeds safety limit ({MAX_XLSX_UNCOMPRESSED_BYTES} bytes)"
            )));
        }

        // Check for OOXML EncryptedPackage entry inside ZIP wrapper (rare non-OLE2 encrypted wrapper)
        if pos + 46 + name_len <= cd.len() {
            let name = String::from_utf8_lossy(&cd[pos + 46..pos + 46 + name_len]);
            if name.eq_ignore_ascii_case("EncryptedPackage")
                || name.eq_ignore_ascii_case("EncryptionInfo")
            {
                return Err(SpecioError::PermissionDenied(
                    "encrypted (password-protected) workbook detected; Specio cannot open encrypted workbooks".into(),
                ));
            }
        }

        let step = 46usize
            .saturating_add(name_len)
            .saturating_add(extra_len)
            .saturating_add(comment_len);
        if pos + step > cd.len() {
            break;
        }
        pos += step;
    }

    // Enforce zip-bomb decompression ratio guard on non-trivial archives (XML compresses ~10-20x normally).
    let denom = total_compressed.max(file_size).max(1);
    if total_uncompressed > 10 * 1024 * 1024
        && total_uncompressed / denom > MAX_XLSX_DECOMPRESSION_RATIO
    {
        return Err(SpecioError::ResourceLimit(format!(
            "workbook '{label}' decompression ratio ({}x) exceeds safety limit ({MAX_XLSX_DECOMPRESSION_RATIO}x)",
            total_uncompressed / denom
        )));
    }

    Ok(())
}

pub fn validate_xlsx_file(path: &Path) -> Result<()> {
    let label = path.to_string_lossy();
    let meta = std::fs::metadata(path).map_err(|e| SpecioError::from_io(e, &label))?;
    let mut file = File::open(path).map_err(|e| SpecioError::from_io(e, &label))?;
    validate_xlsx_bytes(&mut file, meta.len(), &label)
}

fn find_eocd(tail: &[u8]) -> Option<usize> {
    if tail.len() < 22 {
        return None;
    }
    let mut i = tail.len() - 22;
    loop {
        if &tail[i..i + 4] == EOCD_SIG {
            let comment_len = u16::from_le_bytes([tail[i + 20], tail[i + 21]]) as usize;
            if i + 22 + comment_len == tail.len() {
                return Some(i);
            }
        }
        if i == 0 {
            break;
        }
        i -= 1;
    }
    None
}
