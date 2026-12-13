import Foundation
import SwiftStateTree

/// Pipeline component for detecting and decoding transport messages.
///
/// This component centralizes all message decoding logic, supporting multiple encoding formats:
/// - JSON object format (standard)
/// - JSON opcode array format
/// - MessagePack format
///
/// **Performance**: This is a value type (struct) with zero allocation overhead. All logic remains
/// within TransportAdapter's actor isolation domain (no actor hopping).
struct MessageDecodingPipeline: Sendable {
    let codec: any TransportCodec
    let opcodeDecoder: OpcodeTransportMessageDecoder
    
    /// Decode raw data into TransportMessage.
    ///
    /// Codec-first: the join handshake is the router's, before any frame reaches the adapter.
    ///
    /// - Parameter data: Raw message data
    /// - Returns: Decoded TransportMessage
    /// - Throws: Decoding errors if data cannot be parsed
    func decode(_ data: Data) throws -> TransportMessage {
        if codec.encoding == .messagepack {
            return try codec.decodeClientFrame(TransportMessage.self, from: data)
        }

        // Checked before this decode parses it (#362); the decodes below don't check again.
        try PayloadNesting.checkClientJSON(data)
        
        // Detect JSON opcode array format
        if let json = try? JSONSerialization.jsonObject(with: data),
           let array = json as? [Any],
           array.count >= 1,
           let opcode = array[0] as? Int,
           opcode >= 101 && opcode <= 106 {
            return try opcodeDecoder.decode(from: data)
        }
        
        // Standard JSON object format
        return try codec.decode(TransportMessage.self, from: data)
    }
}
