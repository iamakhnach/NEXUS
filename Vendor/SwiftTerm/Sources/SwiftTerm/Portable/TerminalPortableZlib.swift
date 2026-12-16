// NEXUS: там, где нет ни Compression, ни LZ77 (Android), сжатые изображения Kitty (`o=z`) распаковывает приложение.
public enum TerminalPortableZlib {
    /// (данные zlib, предельный размер результата) → распакованные байты.
    nonisolated(unsafe) public static var inflate: (@Sendable ([UInt8], Int) -> [UInt8]?)?
}
