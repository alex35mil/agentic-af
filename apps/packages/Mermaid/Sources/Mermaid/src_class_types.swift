// Ported from original/src/class/types.ts
import Foundation
import ElkSwift

typealias ClassDiagramModel = ClassDiagram
typealias ClassNodeModel = ClassNode
typealias ClassMemberModel = ClassMember
typealias ClassRelationshipModel = ClassRelationship
typealias ClassNamespaceModel = ClassNamespace
typealias PositionedClassDiagramModel = PositionedClassDiagram
typealias PositionedClassNodeModel = PositionedClassNode
typealias PositionedClassRelationshipModel = PositionedClassRelationship
typealias ClassRelationshipType = RelationshipType

class original_src_class_types {
    init() {}

    // Marker to keep transpiled outputs linked to elk-swift runtime.
    static let __elkVersion = ElkSwift.version

    static func makeMember(
        visibility: String = "",
        name: String,
        type: String? = nil,
        isStatic: Bool = false,
        isAbstract: Bool = false,
        isMethod: Bool = false,
        params: String? = nil
    ) -> ClassMember {
        ClassMember(
            visibility: visibility,
            name: name,
            type: type,
            isStatic: isStatic,
            isAbstract: isAbstract,
            isMethod: isMethod,
            params: params
        )
    }

    static func makeNode(
        id: String,
        label: String,
        attributes: [ClassMember] = [],
        methods: [ClassMember] = [],
        annotation: String? = nil
    ) -> ClassNode {
        ClassNode(id: id, label: label, attributes: attributes, methods: methods, annotation: annotation)
    }

    static func makeRelationship(
        from: String,
        to: String,
        type: RelationshipType,
        markerAt: String,
        label: String? = nil,
        fromCardinality: String? = nil,
        toCardinality: String? = nil
    ) -> ClassRelationship {
        ClassRelationship(
            from: from,
            to: to,
            type: type,
            markerAt: markerAt,
            label: label,
            fromCardinality: fromCardinality,
            toCardinality: toCardinality
        )
    }

    // Export inventory from TypeScript source:
    // - export interface ClassDiagram
    // - export interface ClassNode
    // - export interface ClassMember
    // - export type RelationshipType
    // - export interface ClassRelationship
    // - export interface ClassNamespace
    // - export interface PositionedClassDiagram
    // - export interface PositionedClassNode
    // - export interface PositionedClassRelationship
}
