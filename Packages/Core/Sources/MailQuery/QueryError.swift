/// A query that cannot be parsed. Positions are zero-based character offsets into the query text.
public enum QueryError: Error, Sendable, Hashable {
    /// The query is empty or only whitespace.
    case emptyQuery
    case queryTooLong(length: Int, limit: Int)
    case nestingTooDeep(position: Int, limit: Int)
    /// `name:` is not an operator. Quote the text to search for it literally.
    case unknownOperator(name: String, position: Int)
    /// An operator with no value (`from:`), or an empty quoted string. `operatorName` is nil for a bare phrase.
    case emptyValue(operatorName: String?, position: Int)
    /// A value an operator does not accept, such as `has:video`.
    case invalidValue(operatorName: String, value: String, position: Int)
    case invalidDate(value: String, position: Int)
    case invalidSize(value: String, position: Int)
    /// An `older_than:` or `newer_than:` value that isn't digits and a unit (`d`, `w`, `m`, `y`).
    case invalidAge(value: String, position: Int)
    case unterminatedQuote(position: Int)
    /// `position` is the unmatched `(` or `)`.
    case unbalancedParenthesis(position: Int)
    /// `OR`, `-` or a group with nothing to operate on. `position` is where the operand was expected.
    case missingOperand(position: Int)
}
