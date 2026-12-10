import Foundation

/// Writes a one-sheet .xlsx workbook from a query result, with no third-party dependencies.
enum XLSXWriter {
    static let maxCellChars = 32_767
    static let maxSheetNameChars = 31
    static let maxColumnWidth = 60.0

    static func sanitizedSheetName(_ s: String) -> String {
        let banned = Set("[]:*?/\\")
        let cleaned = String(s.filter { !banned.contains($0) }.prefix(maxSheetNameChars))
        return cleaned.trimmingCharacters(in: .whitespaces).isEmpty ? "Results" : cleaned
    }

    static func workbook(_ r: QueryResult, rows: [Int]?, sheetName: String) -> Data {
        var zip = ZipWriter()
        zip.add(path: "[Content_Types].xml", data: utf8(contentTypes))
        zip.add(path: "_rels/.rels", data: utf8(rootRels))
        zip.add(path: "xl/workbook.xml", data: utf8(workbookXML(sanitizedSheetName(sheetName))))
        zip.add(path: "xl/_rels/workbook.xml.rels", data: utf8(workbookRels))
        zip.add(path: "xl/styles.xml", data: utf8(stylesXML))
        zip.add(path: "xl/worksheets/sheet1.xml", data: utf8(sheetXML(r, rows: rows)))
        return zip.finish()
    }

    // MARK: Sheet

    private enum Kind { case number, date, dateTime, text }

    private static func sheetXML(_ r: QueryResult, rows: [Int]?) -> String {
        let selected: [[String?]] = rows.map { idx in idx.compactMap { $0 >= 0 && $0 < r.rows.count ? r.rows[$0] : nil } } ?? r.rows
        let colCount = r.columns.count
        let kinds: [Kind] = (0..<colCount).map { i in
            guard i < r.columnTypes.count else { return .text }
            let t = r.columnTypes[i].lowercased()
            if ResultExport.isNumericType(t) { return .number }
            if t.contains("date") || t.contains("timestamp") { return .date }   // refined per value
            return .text
        }

        var widths = r.columns.map { Double(clip($0).count) }
        var out = #"<?xml version="1.0" encoding="UTF-8" standalone="yes"?>"#
        out += #"<worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">"#
        var sheetData = "<sheetData>"
        if colCount > 0 {
            sheetData += #"<row r="1">"#
            for (i, c) in r.columns.enumerated() {
                sheetData += #"<c r="\#(ref(i, 1))" s="1" t="inlineStr">\#(inline(clip(c)))</c>"#
            }
            sheetData += "</row>"
        }
        for (n, row) in selected.enumerated() {
            let rowNo = n + 2
            var cells = ""
            for i in 0..<colCount {
                guard i < row.count, let v = row[i] else { continue }
                let r = ref(i, rowNo)
                widths[i] = max(widths[i], Double(min(v.count, maxCellChars)))
                if kinds[i] == .number, isNumber(v), significantDigits(v) <= 15 {
                    cells += #"<c r="\#(r)" t="n"><v>\#(v)</v></c>"#
                } else if kinds[i] == .date, let (serial, hasTime) = serial(v) {
                    cells += #"<c r="\#(r)" s="\#(hasTime ? 3 : 2)"><v>\#(serial)</v></c>"#
                } else {
                    cells += #"<c r="\#(r)" t="inlineStr">\#(inline(clip(v)))</c>"#
                }
            }
            if !cells.isEmpty { sheetData += #"<row r="\#(rowNo)">"# + cells + "</row>" }
        }
        sheetData += "</sheetData>"

        if colCount > 0 {
            out += #"<sheetViews><sheetView workbookViewId="0"><pane ySplit="1" topLeftCell="A2" activePane="bottomLeft" state="frozen"/></sheetView></sheetViews>"#
            out += "<cols>"
            for (i, w) in widths.enumerated() {
                out += #"<col min="\#(i + 1)" max="\#(i + 1)" width="\#(min(maxColumnWidth, w + 2))" customWidth="1"/>"#
            }
            out += "</cols>"
        }
        out += sheetData
        if colCount > 0 {
            out += #"<autoFilter ref="A1:\#(ref(colCount - 1, selected.count + 1))"/>"#
        }
        out += "</worksheet>"
        return out
    }

    // MARK: Values

    private static func isNumber(_ s: String) -> Bool {
        s.range(of: #"^-?(0|[1-9][0-9]*)(\.[0-9]+)?([eE][+-]?[0-9]+)?$"#, options: .regularExpression) != nil
    }

    /// Digits in the mantissa, ignoring sign, leading zeros, the decimal point and any exponent.
    /// Excel stores numbers as doubles, so more than 15 would be silently rounded.
    private static func significantDigits(_ s: String) -> Int {
        let mantissa = s.split(whereSeparator: { $0 == "e" || $0 == "E" }).first ?? ""
        var m = String(mantissa)
        if m.contains(".") {
            while m.hasSuffix("0") { m.removeLast() }
            if m.hasSuffix(".") { m.removeLast() }
        }
        return m.filter { $0.isNumber }.drop(while: { $0 == "0" }).count
    }

    /// Excel serial for "yyyy-MM-dd" or "yyyy-MM-dd[ T]HH:mm:ss[.fff]"; day 0 is 1899-12-30.
    private static func serial(_ s: String) -> (String, Bool)? {
        let parts = s.split(whereSeparator: { $0 == " " || $0 == "T" }).map(String.init)
        guard parts.count == 1 || parts.count == 2 else { return nil }
        let d = parts[0].split(separator: "-", omittingEmptySubsequences: false).compactMap { Int($0) }
        guard d.count == 3, (1...12).contains(d[1]), (1...31).contains(d[2]), d[0] >= 1900 else { return nil }
        let days = daysFromCivil(d[0], d[1], d[2]) - daysFromCivil(1899, 12, 30)
        guard parts.count == 2 else { return ("\(days)", false) }
        let t = parts[1].split(separator: ":", omittingEmptySubsequences: false)
        guard t.count == 3, let h = Int(t[0]), let m = Int(t[1]), let sec = Double(t[2]),
              (0..<24).contains(h), (0..<60).contains(m), sec >= 0, sec < 61 else { return nil }
        let frac = (Double(h * 3600 + m * 60) + sec) / 86_400
        return ("\(Double(days) + frac)", true)
    }

    private static func daysFromCivil(_ y0: Int, _ m: Int, _ d: Int) -> Int {
        let y = m <= 2 ? y0 - 1 : y0
        let era = (y >= 0 ? y : y - 399) / 400
        let yoe = y - era * 400
        let doy = (153 * (m + (m > 2 ? -3 : 9)) + 2) / 5 + d - 1
        let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
        return era * 146_097 + doe - 719_468
    }

    private static func clip(_ s: String) -> String {
        s.count > maxCellChars ? String(s.prefix(maxCellChars - 1)) + "…" : s
    }

    private static func inline(_ s: String) -> String {
        #"<is><t xml:space="preserve">\#(escape(s))</t></is>"#
    }

    private static func escape(_ s: String) -> String {
        var out = ""
        out.reserveCapacity(s.utf8.count)
        for u in s.unicodeScalars {
            switch u {
            case "&": out += "&amp;"
            case "<": out += "&lt;"
            case ">": out += "&gt;"
            case "\"": out += "&quot;"
            case "\t", "\n": out.unicodeScalars.append(u)
            default:
                if u.value < 0x20 || u.value == 0xFFFE || u.value == 0xFFFF { continue }
                out.unicodeScalars.append(u)
            }
        }
        return out
    }

    private static func ref(_ col: Int, _ row: Int) -> String {
        var n = col, letters = ""
        repeat {
            letters = String(UnicodeScalar(UInt8(65 + n % 26))) + letters
            n = n / 26 - 1
        } while n >= 0
        return "\(letters)\(row)"
    }

    private static func utf8(_ s: String) -> Data { Data(s.utf8) }

    // MARK: Static parts

    private static let xmlHeader = #"<?xml version="1.0" encoding="UTF-8" standalone="yes"?>"#

    private static let contentTypes = xmlHeader + """
    <Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types"><Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/><Default Extension="xml" ContentType="application/xml"/><Override PartName="/xl/workbook.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.sheet.main+xml"/><Override PartName="/xl/worksheets/sheet1.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml"/><Override PartName="/xl/styles.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.styles+xml"/></Types>
    """

    private static let rootRels = xmlHeader + """
    <Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="xl/workbook.xml"/></Relationships>
    """

    private static func workbookXML(_ name: String) -> String {
        xmlHeader + """
        <workbook xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships"><sheets><sheet name="\(escape(name))" sheetId="1" r:id="rId1"/></sheets></workbook>
        """
    }

    private static let workbookRels = xmlHeader + """
    <Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet1.xml"/><Relationship Id="rId2" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/styles" Target="styles.xml"/></Relationships>
    """

    private static let stylesXML = xmlHeader + """
    <styleSheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"><numFmts count="2"><numFmt numFmtId="164" formatCode="yyyy\\-mm\\-dd"/><numFmt numFmtId="165" formatCode="yyyy\\-mm\\-dd\\ hh:mm:ss"/></numFmts><fonts count="2"><font><sz val="11"/><name val="Calibri"/></font><font><b/><sz val="11"/><name val="Calibri"/></font></fonts><fills count="2"><fill><patternFill patternType="none"/></fill><fill><patternFill patternType="gray125"/></fill></fills><borders count="1"><border><left/><right/><top/><bottom/><diagonal/></border></borders><cellStyleXfs count="1"><xf numFmtId="0" fontId="0" fillId="0" borderId="0"/></cellStyleXfs><cellXfs count="4"><xf numFmtId="0" fontId="0" fillId="0" borderId="0" xfId="0"/><xf numFmtId="0" fontId="1" fillId="0" borderId="0" xfId="0" applyFont="1"/><xf numFmtId="164" fontId="0" fillId="0" borderId="0" xfId="0" applyNumberFormat="1"/><xf numFmtId="165" fontId="0" fillId="0" borderId="0" xfId="0" applyNumberFormat="1"/></cellXfs><cellStyles count="1"><cellStyle name="Normal" xfId="0" builtinId="0"/></cellStyles></styleSheet>
    """
}
