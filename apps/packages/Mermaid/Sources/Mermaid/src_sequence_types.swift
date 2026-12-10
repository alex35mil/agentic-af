// Ported from original/src/sequence/types.ts
import Foundation
import ElkSwift

typealias Actor = SequenceActor
typealias Message = SequenceMessage
typealias Block = SequenceBlock
typealias Note = SequenceNote
typealias PositionedActor = PositionedSequenceActor
typealias Lifeline = SequenceLifeline
typealias PositionedMessage = PositionedSequenceMessage
typealias Activation = SequenceActivation
typealias PositionedBlock = PositionedSequenceBlock
typealias PositionedNote = PositionedSequenceNote

class original_src_sequence_types {
    init() {}

    // Marker to keep transpiled outputs linked to elk-swift runtime.
    static let __elkVersion = ElkSwift.version

    static func makeActor(id: String, label: String, type: String = "participant") -> SequenceActor {
        SequenceActor(id: id, label: label, type: type)
    }

    static func makeMessage(
        from: String,
        to: String,
        label: String,
        lineStyle: String = "solid",
        arrowHead: String = "open",
        activate: Bool = false,
        deactivate: Bool = false
    ) -> SequenceMessage {
        SequenceMessage(
            from: from,
            to: to,
            label: label,
            lineStyle: lineStyle,
            arrowHead: arrowHead,
            activate: activate,
            deactivate: deactivate
        )
    }

    static func makeDiagram(
        actors: [SequenceActor] = [],
        messages: [SequenceMessage] = [],
        blocks: [SequenceBlock] = [],
        notes: [SequenceNote] = []
    ) -> SequenceDiagram {
        SequenceDiagram(actors: actors, messages: messages, blocks: blocks, notes: notes)
    }

    // Export inventory from TypeScript source:
    // - export interface SequenceDiagram
    // - export interface Actor
    // - export interface Message
    // - export interface Block
    // - export interface Note
    // - export interface PositionedSequenceDiagram
    // - export interface PositionedActor
    // - export interface Lifeline
    // - export interface PositionedMessage
    // - export interface Activation
    // - export interface PositionedBlock
    // - export interface PositionedNote
}
