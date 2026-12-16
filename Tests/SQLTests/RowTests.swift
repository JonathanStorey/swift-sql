import SQL
import Testing

@Test func literalKeepsColumnOrder() {
    let row: Row = ["id": 1, "name": "Ada", "score": 9.5, "isActive": true, "nickname": nil]
    #expect(row.columns.map(\.name) == ["id", "name", "score", "isActive", "nickname"])
    #expect(row.values == [.integer(1), .text("Ada"), .real(9.5), .integer(1), .null])
}

@Test func subscriptDistinguishesMissingFromNull() {
    let row: Row = ["nickname": nil]
    #expect(row["nickname"] == Row.Value.null)
    #expect(row["missing"] == nil)
}

@Test func subscriptReplacesAppendsAndRemoves() {
    var row: Row = ["id": 1]
    row["id"] = 2
    row["name"] = "Ada"
    #expect(row.values == [.integer(2), .text("Ada")])

    row["id"] = nil
    #expect(row.columns.map(\.name) == ["name"])
    #expect(row.values == [.text("Ada")])
}

@Test func iteratesFields() {
    let row: Row = ["id": 1, "name": "Ada"]
    #expect(row.count == 2)
    #expect(row.map(\.column.name) == ["id", "name"])
    #expect(row.map(\.value) == [.integer(1), .text("Ada")])
    #expect(row[1].column == Row.Column("name"))
    #expect(row[1].value == .text("Ada"))
}
