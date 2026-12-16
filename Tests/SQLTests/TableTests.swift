import SQL
import Testing

@Table struct Person {}
@Table("people") struct Employee {}

@Test func tableNameDefaultsToTypeName() {
    #expect(Person.tableName == "Person")
}

@Test func tableNameUsesArgument() {
    #expect(Employee.tableName == "people")
}
