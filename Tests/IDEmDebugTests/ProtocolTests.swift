import XCTest
@testable import IDEmDebug

final class ProtocolTests: XCTestCase {
    private func packet(_ xml: String) -> Data {
        var d = Data("\(xml.utf8.count)".utf8); d.append(0); d.append(Data(xml.utf8)); d.append(0); return d
    }

    func testFramingSplitReadsAndMultiplePackets() {
        var p = PacketParser()
        let a = packet("<init a=\"1\"/>"), b = packet("<response x=\"é\"/>")
        let all = a + b
        var out: [String] = []
        for byte in all { out += p.feed(Data([byte])) }
        XCTAssertEqual(out, ["<init a=\"1\"/>", "<response x=\"é\"/>"])
        var q = PacketParser()
        XCTAssertEqual(q.feed(all).count, 2)
        XCTAssertEqual(q.feed(Data()).count, 0)
        XCTAssertEqual(q.feed(a.prefix(5)).count, 0)
        XCTAssertEqual(q.feed(a.dropFirst(5)), ["<init a=\"1\"/>"])
    }

    func testCommandEncoding() {
        let d = DBGpCommand.encode("eval", txid: 7, args: ["-d", "0"], data: "1+1")
        XCTAssertEqual(d.last, 0)
        XCTAssertEqual(String(decoding: d.dropLast(), as: UTF8.self), "eval -i 7 -d 0 -- MSsx")
        XCTAssertEqual(String(decoding: DBGpCommand.encode("run", txid: 1).dropLast(), as: UTF8.self), "run -i 1")
        XCTAssertEqual(DBGpCommand.quote("$a['x y']"), "\"$a['x y']\"")
        XCTAssertEqual(DBGpCommand.quote("$a"), "$a")
    }

    func testInitAndBreakAndStream() throws {
        let i = try DBGpXMLParser.parse("<init xmlns=\"urn:debugger_protocol_v1\" xmlns:xdebug=\"https://xdebug.org/dbgp/xdebug\" fileuri=\"file:///var/www/a%20b.php\" language=\"PHP\" idekey=\"K\"/>")
        XCTAssertEqual(i.name, "init"); XCTAssertEqual(i.attr("idekey"), "K")
        let b = try DBGpXMLParser.parse("<response command=\"run\" status=\"break\" reason=\"ok\" transaction_id=\"3\"><xdebug:message filename=\"file:///x.php\" lineno=\"5\"/></response>")
        XCTAssertEqual(b.attr("status"), "break")
        XCTAssertEqual(b.child("message")?.attr("lineno"), "5")
        let s = try DBGpXMLParser.parse("<stream type=\"stdout\" encoding=\"base64\"><![CDATA[SGVsbG8K]]></stream>")
        XCTAssertEqual(s.decodedText, "Hello\n")
    }

    func testStackAndErrorAndContext() throws {
        let st = try DBGpXMLParser.parse("""
        <response command="stack_get" transaction_id="4"><stack where="{main}" level="1" type="file" filename="file:///var/www/html/index.php" lineno="3"/>
        <stack where="App\\Foo-&gt;bar" level="0" type="file" filename="file:///var/www/html/src/a%20b.php" lineno="42"/></response>
        """)
        let m = PathMapper(mappings: [PathMapping(serverPath: "/var/www/html", localPath: "/Users/me/app")])
        let frames = DBGpDecoder.frames(from: st, mapper: m)
        XCTAssertEqual(frames.count, 2)
        XCTAssertEqual(frames[1].path, "/Users/me/app/src/a b.php")
        XCTAssertEqual(frames[1].line, 41)
        XCTAssertEqual(frames[1].function, "App\\Foo->bar")

        let err = try DBGpXMLParser.parse("<response command=\"eval\" transaction_id=\"5\"><error code=\"206\"><message><![CDATA[error evaluating code]]></message></error></response>")
        guard case .engine(let code, let msg)? = DBGpDecoder.errorIfAny(err) else { return XCTFail() }
        XCTAssertEqual(code, 206); XCTAssertEqual(msg, "error evaluating code")

        let ctx = try DBGpXMLParser.parse("""
        <response command="context_get" context="0" transaction_id="6">
        <property name="$s" fullname="$s" type="string" size="5" encoding="base64"><![CDATA[aGVsbG8=]]></property>
        <property name="$n" fullname="$n" type="int"><![CDATA[42]]></property>
        <property name="$b" fullname="$b" type="bool"><![CDATA[1]]></property>
        <property name="$z" fullname="$z" type="null"/>
        <property name="$arr" fullname="$arr" type="array" children="1" numchildren="2" page="0" pagesize="100">
          <property name="0" fullname="$arr[0]" type="int"><![CDATA[1]]></property>
          <property name="k" fullname="$arr['k']" type="string" size="1" encoding="base64"><![CDATA[eA==]]></property>
        </property>
        <property name="$o" fullname="$o" type="object" classname="App\\User" children="1" numchildren="3"/>
        </response>
        """)
        let vars = ctx.children(named: "property").map { DBGpDecoder.property($0, context: 0) }
        XCTAssertEqual(vars.map(\.value), ["\"hello\"", "42", "true", "null", "array(2)", "App\\User"])
        XCTAssertEqual(vars[4].hasChildren, true); XCTAssertEqual(vars[4].numChildren, 2)
        XCTAssertEqual(vars[5].className, "App\\User")
        let kids = ctx.children(named: "property")[4].children(named: "property").map { DBGpDecoder.property($0, context: 0) }
        XCTAssertEqual(kids.map(\.fullName), ["$arr[0]", "$arr['k']"])
        XCTAssertEqual(kids[1].value, "\"x\"")
    }

    func testPathMapping() {
        let m = PathMapper(mappings: [
            PathMapping(serverPath: "/var/www", localPath: "/Users/me/www"),
            PathMapping(serverPath: "/var/www/html/", localPath: "/Users/me/code/app"),
        ])
        XCTAssertEqual(m.toLocal("/var/www/html/src/A.php"), "/Users/me/code/app/src/A.php")
        XCTAssertEqual(m.toLocal("/var/www/other/B.php"), "/Users/me/www/other/B.php")
        XCTAssertEqual(m.toLocal("/var/wwwx/B.php"), "/var/wwwx/B.php")
        XCTAssertEqual(m.toLocal("/opt/x.php"), "/opt/x.php")
        XCTAssertEqual(m.toServer("/Users/me/code/app/src/A.php"), "/var/www/html/src/A.php")
        XCTAssertEqual(m.toServer("/elsewhere/a.php"), "/elsewhere/a.php")
        XCTAssertEqual(PathMapper.path(fromURI: "file:///Users/me/My%20Code/a%C3%A9.php"), "/Users/me/My Code/aé.php")
        XCTAssertEqual(PathMapper.uri(forPath: "/Users/me/My Code/a.php"), "file:///Users/me/My%20Code/a.php")
        XCTAssertEqual(PathMapper.path(fromURI: PathMapper.uri(forPath: "/a b/c#d.php")), "/a b/c#d.php")
    }
}
