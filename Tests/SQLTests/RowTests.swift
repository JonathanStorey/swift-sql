import SQL
import Testing

@Test func literalKeepsColumnOrder() {
    let row: Row = ["id": 1, "name": "Ada", "score": 9.5, "isActive": true, "nickname": nil]
    #expect(row.schema.map(\.name) == ["id", "name", "score", "isActive", "nickname"])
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
    #expect(row.schema.map(\.name) == ["name"])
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

@Test func schemaCanBeBuiltByHand() {
    var schema: Row.Schema = [Row.Column("id", affinity: .text, options: [.primaryKey, .notNull])]
    schema.append(Row.Column("name", affinity: .text))
    schema.insert(Row.Column("age", affinity: .integer), at: 1)
    #expect(schema.map(\.name) == ["id", "age", "name"])
    #expect(schema["age"]?.affinity == .integer)
    #expect(schema["missing"] == nil)

    schema.remove(at: 1)
    let row: Row = Row(schema: schema, values: [.text("E621"), .text("Ada")])
    #expect(row["name"] == .text("Ada"))
    #expect(row.schema == [Row.Column("id", affinity: .text, options: [.primaryKey, .notNull]), Row.Column("name", affinity: .text)])
}
