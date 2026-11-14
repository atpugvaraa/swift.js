import SwiftSyntax

/// Views and models declared across all files of the Swift module, and the TypeScript
/// module each file is emitted to, so files can use each other's declarations.
public struct ProjectSymbols {
    /// View name -> its props and module
    public var views: [String: (props: [IRClosureParameter], module: String)] = [:]
    /// Model struct name -> module
    public var models: [String: String] = [:]
    /// Views whose body root sets `.navigationTitle` (they render their own page)
    public var pageViews: Set<String> = []
    /// Enum name -> its cases and module
    public var enums: [String: (cases: [String], module: String)] = [:]

    public init() {}

    /// Collects declarations from parsed files (`module` is where each file is emitted).
    public static func collect(_ files: [(syntax: SourceFileSyntax, module: String)]) -> ProjectSymbols {
        var symbols = ProjectSymbols()
        let structs = files.flatMap { file in
            file.syntax.statements.compactMap { $0.item.as(StructDeclSyntax.self) }.map { ($0, file.module) }
        }
        for (decl, module) in structs where !isView(decl) {
            symbols.models[decl.name.text] = module
        }
        for file in files {
            for decl in file.syntax.statements.compactMap({ $0.item.as(EnumDeclSyntax.self) }) {
                symbols.enums[decl.name.text] = (enumCases(decl), file.module)
            }
        }
        // Prop types may mention models and enums from any file
        let types = LoweringContext()
        types.modelTypes = Set(symbols.models.keys)
        types.enumTypes = symbols.enums.mapValues(\.cases)
        for (decl, module) in structs where isView(decl) {
            symbols.views[decl.name.text] = (FileLowerer.declaredProps(decl, types: types), module)
            if setsNavigationTitle(decl) { symbols.pageViews.insert(decl.name.text) }
        }
        return symbols
    }

    /// Case names of an enum declaration, in order.
    static func enumCases(_ decl: EnumDeclSyntax) -> [String] {
        decl.memberBlock.members.compactMap { $0.decl.as(EnumCaseDeclSyntax.self) }
            .flatMap { $0.elements.map(\.name.text) }
    }

    /// Whether the outermost modifier chain of a View's `body` includes `.navigationTitle`.
    static func setsNavigationTitle(_ decl: StructDeclSyntax) -> Bool {
        for member in decl.memberBlock.members {
            guard let binding = member.decl.as(VariableDeclSyntax.self)?.bindings.first,
                  binding.pattern.as(IdentifierPatternSyntax.self)?.identifier.text == "body",
                  case .getter(let items)? = binding.accessorBlock?.accessors, items.count == 1,
                  var expr = items.first.flatMap({ $0.item.as(ExprSyntax.self) ?? $0.item.as(ExpressionStmtSyntax.self)?.expression })
            else { continue }
            while let call = expr.as(FunctionCallExprSyntax.self),
                  let member = call.calledExpression.as(MemberAccessExprSyntax.self), let base = member.base {
                if member.declName.baseName.text == "navigationTitle" { return true }
                expr = base
            }
        }
        return false
    }

    /// `struct X: View`
    static func isView(_ decl: StructDeclSyntax) -> Bool {
        decl.inheritanceClause?.inheritedTypes.contains {
            $0.type.as(IdentifierTypeSyntax.self)?.name.text == "View"
        } ?? false
    }
}
