//
//  IRStatement.swift
//  swiftjs
//
//  Intermediate Representation of Swift statements
//

import Foundation

/// Intermediate representation of a Swift statement
/// Covers control flow, assignments, declarations, etc.
public indirect enum IRStatement {
    // MARK: - Expression
    case expression(IRExpression)
    
    // MARK: - Variable Declarations
    case variableDeclaration(name: String, isLet: Bool, value: IRExpression)
    
    // MARK: - Legacy Assignment (kept for backward compat, prefer IRExpression.assignment)
    case assignment(variable: String, value: IRExpression)
    case augmentedAssignment(variable: String, op: String, value: IRExpression)
    
    // MARK: - Control Flow
    case ifStatement(condition: IRExpression, thenBranch: [IRStatement], elseBranch: [IRStatement]?)
    case guardStatement(condition: IRExpression, body: [IRStatement])
    case switchStatement(value: IRExpression, cases: [IRSwitchCase])
    case forLoop(variable: String, sequence: IRExpression, body: [IRStatement])
    case whileLoop(condition: IRExpression, body: [IRStatement])
    
    // MARK: - Functions
    /// A View method, emitted as `const name = (params) => { body };`
    case functionDeclaration(name: String, parameters: [IRClosureParameter], body: [IRStatement])

    // MARK: - Enums
    /// A Swift enum without associated values: a string-union type plus `allCases`
    case enumeration(name: String, cases: [String])

    // MARK: - Grouping
    /// `{ … }`: a scoped block (e.g. an `if let` with its binding)
    case block([IRStatement])
    /// Several statements emitted in place, sharing the enclosing scope (e.g. `guard let`)
    case sequence([IRStatement])

    // MARK: - Models
    /// A model struct: a TypeScript type plus a memberwise-initializer function
    case model(name: String, fields: [IRModelField])

    // MARK: - Return/Break/Continue
    case returnStatement(IRExpression?)
    case breakStatement
    case continueStatement
}

// MARK: - Supporting Types

/// Pattern in a switch case
public enum IRSwitchPattern {
    /// Matches a specific expression value
    case expression(IRExpression)
    
    /// The default/wildcard case
    case `default`
}

/// A case in a switch statement
public class IRSwitchCase: BaseIRNode {
    public let pattern: IRSwitchPattern
    public let body: [IRStatement]
    
    public init(
        pattern: IRSwitchPattern,
        body: [IRStatement] = [],
        sourceLocation: SourceLocation? = nil
    ) {
        self.pattern = pattern
        self.body = body
        super.init(sourceLocation: sourceLocation)
    }
}

/// A stored property of a model struct.
public struct IRModelField {
    public let name: String
    public let type: String
    /// Value used when the initializer doesn't receive one
    public let defaultValue: IRExpression?
    /// Whether Swift's memberwise initializer takes it (`let` with a default value is excluded)
    public let isParameter: Bool
}
