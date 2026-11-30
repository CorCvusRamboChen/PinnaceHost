import Foundation

// CBOR (RFC 8949) as the control messages use it. A value has one encoding, and the decoder takes no other: integer
// map keys in ascending order, the shortest integers and lengths, floats as f32 when that is exact and as f64
// otherwise, and absent optionals left out. Only what those messages need is here: no tags, no indefinite lengths, no
// text keys, no null, no half-precision floats.

struct CBOREncoder {
  func encode(_ value: some Encodable) throws -> Data {
    let root = Slot()
    try box(value, into: root)
    var data = Data()
    try write(root, to: &data)
    return data
  }
}

struct CBORDecoder {
  /// Fails on anything that isn't exactly one value of this profile, and on a map field the type never reads.
  func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
    var parser = Parser(bytes: [UInt8](data))
    let value = try parser.item(depth: 0)
    guard parser.isAtEnd else { throw corrupt("bytes after the value") }
    let log = Log()
    let decoded = try SingleReader(value: value, log: log).decode(type)
    guard log.maps.allSatisfy({ map in map.entries.keys.allSatisfy { map.used.contains($0) } }) else {
      throw corrupt("a field the type doesn't have")
    }
    return decoded
  }
}

func corrupt(_ reason: String) -> DecodingError {
  .dataCorrupted(.init(codingPath: [], debugDescription: reason))
}

/// The messages have no null: only a map's field may be absent, by being left out.
private func noNull() -> EncodingError {
  .invalidValue(NSNull(), .init(codingPath: [], debugDescription: "CBOR messages have no null"))
}

private func mismatch<T>(_ type: T.Type) -> DecodingError {
  .typeMismatch(type, .init(codingPath: [], debugDescription: "CBOR value doesn't fit \(type)"))
}

// MARK: - Encoding

/// A value on its way to bytes: one encoded item, or the entries of a map, or the elements of an array, written in
/// turn once everything is in.
private final class Slot {
  var item: Data?
  var map: [(key: Int, value: Slot)]?
  var array: [Slot]?
}

private func box(_ value: some Encodable, into slot: Slot) throws {
  switch value {
  case let bool as Bool: slot.item = Data([bool ? 0xf5 : 0xf4])
  case let text as String: slot.item = header(3, UInt64(text.utf8.count)) + Data(text.utf8)
  case let bytes as Data: slot.item = header(2, UInt64(bytes.count)) + bytes
  case let double as Double: slot.item = floatItem(double)
  case let float as Float: slot.item = floatItem(Double(float))
  case let integer as any BinaryInteger: slot.item = integerItem(integer)
  default: try value.encode(to: Writer(slot: slot))
  }
}

private func integerItem(_ integer: some BinaryInteger) -> Data {
  if let unsigned = UInt64(exactly: integer) { return header(0, unsigned) }
  return header(1, UInt64(-1 - Int64(integer)))
}

/// NaN has many bit patterns and one encoding, so it is written as the one quiet NaN.
private func floatItem(_ value: Double) -> Data {
  if value.isNaN { return Data([0xfa]) + bigEndian(Float.nan.bitPattern) }
  guard let single = Float(exactly: value) else { return Data([0xfb]) + bigEndian(value.bitPattern) }
  return Data([0xfa]) + bigEndian(single.bitPattern)
}

private func header(_ major: UInt8, _ argument: UInt64) -> Data {
  let bits = major << 5
  switch argument {
  case ..<24: return Data([bits | UInt8(argument)])
  case ..<0x100: return Data([bits | 24, UInt8(argument)])
  case ..<0x1_0000: return Data([bits | 25]) + bigEndian(UInt16(argument))
  case ..<0x1_0000_0000: return Data([bits | 26]) + bigEndian(UInt32(argument))
  default: return Data([bits | 27]) + bigEndian(argument)
  }
}

private func bigEndian(_ value: some FixedWidthInteger) -> Data {
  var data = Data()
  data.appendBigEndian(value)
  return data
}

private func write(_ slot: Slot, to data: inout Data) throws {
  if let item = slot.item {
    data.append(item)
    return
  }
  if let map = slot.map {
    data.append(header(5, UInt64(map.count)))
    for entry in map.sorted(by: { $0.key < $1.key }) {
      data.append(header(0, UInt64(entry.key)))
      try write(entry.value, to: &data)
    }
    return
  }
  if let array = slot.array {
    data.append(header(4, UInt64(array.count)))
    for element in array { try write(element, to: &data) }
    return
  }
  // A slot nothing was written to would be a null.
  throw noNull()
}

private struct Writer: Encoder {
  let slot: Slot
  var codingPath: [any CodingKey] { [] }
  var userInfo: [CodingUserInfoKey: Any] { [:] }

  func container<Key: CodingKey>(keyedBy _: Key.Type) -> KeyedEncodingContainer<Key> {
    slot.map = []
    return KeyedEncodingContainer(KeyedWriter<Key>(slot: slot))
  }

  func unkeyedContainer() -> any UnkeyedEncodingContainer {
    slot.array = []
    return UnkeyedWriter(slot: slot)
  }

  func singleValueContainer() -> any SingleValueEncodingContainer {
    SingleWriter(slot: slot)
  }
}

/// Every key is a `CodingKey` with an `Int` value: the field's index in its type's declaration, as the protocol spec
/// numbers them.
private struct KeyedWriter<Key: CodingKey>: KeyedEncodingContainerProtocol {
  let slot: Slot
  var codingPath: [any CodingKey] { [] }

  /// An absent optional is no entry at all.
  mutating func encodeNil(forKey key: Key) {}

  mutating func encode(_ value: Bool, forKey key: Key) throws { try put(value, key) }
  mutating func encode(_ value: String, forKey key: Key) throws { try put(value, key) }
  mutating func encode(_ value: Double, forKey key: Key) throws { try put(value, key) }
  mutating func encode(_ value: Float, forKey key: Key) throws { try put(value, key) }
  mutating func encode(_ value: Int, forKey key: Key) throws { try put(value, key) }
  mutating func encode(_ value: Int8, forKey key: Key) throws { try put(value, key) }
  mutating func encode(_ value: Int16, forKey key: Key) throws { try put(value, key) }
  mutating func encode(_ value: Int32, forKey key: Key) throws { try put(value, key) }
  mutating func encode(_ value: Int64, forKey key: Key) throws { try put(value, key) }
  mutating func encode(_ value: UInt, forKey key: Key) throws { try put(value, key) }
  mutating func encode(_ value: UInt8, forKey key: Key) throws { try put(value, key) }
  mutating func encode(_ value: UInt16, forKey key: Key) throws { try put(value, key) }
  mutating func encode(_ value: UInt32, forKey key: Key) throws { try put(value, key) }
  mutating func encode(_ value: UInt64, forKey key: Key) throws { try put(value, key) }
  mutating func encode<T: Encodable>(_ value: T, forKey key: Key) throws { try put(value, key) }

  mutating func nestedContainer<NestedKey: CodingKey>(keyedBy _: NestedKey.Type, forKey key: Key) -> KeyedEncodingContainer<NestedKey> {
    let child = entry(key)
    child.map = []
    return KeyedEncodingContainer(KeyedWriter<NestedKey>(slot: child))
  }

  mutating func nestedUnkeyedContainer(forKey key: Key) -> any UnkeyedEncodingContainer {
    let child = entry(key)
    child.array = []
    return UnkeyedWriter(slot: child)
  }

  mutating func superEncoder() -> any Encoder { fatalError("CBOR messages have no superclass encoding") }
  mutating func superEncoder(forKey key: Key) -> any Encoder { fatalError("CBOR messages have no superclass encoding") }

  private func entry(_ key: Key) -> Slot {
    let child = Slot()
    slot.map?.append((key: key.intValue!, value: child))
    return child
  }

  private func put(_ value: some Encodable, _ key: Key) throws {
    try box(value, into: entry(key))
  }
}

private struct UnkeyedWriter: UnkeyedEncodingContainer {
  let slot: Slot
  var codingPath: [any CodingKey] { [] }
  var count: Int { slot.array?.count ?? 0 }

  mutating func encodeNil() throws { throw noNull() }

  mutating func encode(_ value: Bool) throws { try put(value) }
  mutating func encode(_ value: String) throws { try put(value) }
  mutating func encode(_ value: Double) throws { try put(value) }
  mutating func encode(_ value: Float) throws { try put(value) }
  mutating func encode(_ value: Int) throws { try put(value) }
  mutating func encode(_ value: Int8) throws { try put(value) }
  mutating func encode(_ value: Int16) throws { try put(value) }
  mutating func encode(_ value: Int32) throws { try put(value) }
  mutating func encode(_ value: Int64) throws { try put(value) }
  mutating func encode(_ value: UInt) throws { try put(value) }
  mutating func encode(_ value: UInt8) throws { try put(value) }
  mutating func encode(_ value: UInt16) throws { try put(value) }
  mutating func encode(_ value: UInt32) throws { try put(value) }
  mutating func encode(_ value: UInt64) throws { try put(value) }
  mutating func encode<T: Encodable>(_ value: T) throws { try put(value) }

  mutating func nestedContainer<NestedKey: CodingKey>(keyedBy _: NestedKey.Type) -> KeyedEncodingContainer<NestedKey> {
    let child = element()
    child.map = []
    return KeyedEncodingContainer(KeyedWriter<NestedKey>(slot: child))
  }

  mutating func nestedUnkeyedContainer() -> any UnkeyedEncodingContainer {
    let child = element()
    child.array = []
    return UnkeyedWriter(slot: child)
  }

  mutating func superEncoder() -> any Encoder { fatalError("CBOR messages have no superclass encoding") }

  private func element() -> Slot {
    let child = Slot()
    slot.array?.append(child)
    return child
  }

  private func put(_ value: some Encodable) throws {
    try box(value, into: element())
  }
}

private struct SingleWriter: SingleValueEncodingContainer {
  let slot: Slot
  var codingPath: [any CodingKey] { [] }

  mutating func encodeNil() throws { throw noNull() }

  mutating func encode(_ value: Bool) throws { try box(value, into: slot) }
  mutating func encode(_ value: String) throws { try box(value, into: slot) }
  mutating func encode(_ value: Double) throws { try box(value, into: slot) }
  mutating func encode(_ value: Float) throws { try box(value, into: slot) }
  mutating func encode(_ value: Int) throws { try box(value, into: slot) }
  mutating func encode(_ value: Int8) throws { try box(value, into: slot) }
  mutating func encode(_ value: Int16) throws { try box(value, into: slot) }
  mutating func encode(_ value: Int32) throws { try box(value, into: slot) }
  mutating func encode(_ value: Int64) throws { try box(value, into: slot) }
  mutating func encode(_ value: UInt) throws { try box(value, into: slot) }
  mutating func encode(_ value: UInt8) throws { try box(value, into: slot) }
  mutating func encode(_ value: UInt16) throws { try box(value, into: slot) }
  mutating func encode(_ value: UInt32) throws { try box(value, into: slot) }
  mutating func encode(_ value: UInt64) throws { try box(value, into: slot) }
  mutating func encode<T: Encodable>(_ value: T) throws { try box(value, into: slot) }
}

// MARK: - Decoding

private enum CBORValue {
  case unsigned(UInt64)
  /// The negative integer -1 - n.
  case negative(UInt64)
  case float(Double)
  case bytes(Data)
  case text(String)
  case bool(Bool)
  case array([CBORValue])
  case map([Int: CBORValue])
}

/// The parsed form of a map: the entries, and the keys something read. A key nothing read is a field the type doesn't
/// have, which the decoder refuses.
private final class MapState {
  let entries: [Int: CBORValue]
  var used: Set<Int> = []

  init(_ entries: [Int: CBORValue]) {
    self.entries = entries
  }
}

private final class Log {
  var maps: [MapState] = []
}

private struct Parser {
  let bytes: [UInt8]
  var offset = 0

  var isAtEnd: Bool { offset == bytes.count }

  mutating func item(depth: Int) throws -> CBORValue {
    guard depth < 64 else { throw corrupt("nested too deeply") }
    let head = UInt8(try uint(1))
    let major = head >> 5
    let info = head & 0x1f
    switch major {
    case 0: return .unsigned(try argument(info))
    case 1: return .negative(try argument(info))
    case 2: return .bytes(Data(try take(try length(info))))
    case 3:
      // Validated as it stands: `String(bytes:encoding:)` would drop a byte order mark, a second form of the same text.
      guard let text = String(validating: try take(try length(info)), as: UTF8.self) else { throw corrupt("text isn't UTF-8") }
      return .text(text)
    case 4:
      // Appended one at a time: `map` would set aside room for as many items as the peer claims before reading one.
      var items: [CBORValue] = []
      for _ in 0..<(try length(info)) { items.append(try item(depth: depth + 1)) }
      return .array(items)
    case 5:
      let count = try length(info)
      var entries: [Int: CBORValue] = [:]
      var previous = -1
      for _ in 0..<count {
        guard case .unsigned(let key) = try item(depth: depth + 1), let index = Int(exactly: key), index > previous
        else { throw corrupt("map keys aren't ascending integers") }
        previous = index
        entries[index] = try item(depth: depth + 1)
      }
      return .map(entries)
    case 7: return try simple(info)
    default: throw corrupt("CBOR major type \(major) isn't used")
    }
  }

  private mutating func simple(_ info: UInt8) throws -> CBORValue {
    switch info {
    case 20: return .bool(false)
    case 21: return .bool(true)
    case 26:
      // The one NaN, or any number.
      let single = Float(bitPattern: UInt32(try uint(4)))
      guard !single.isNaN || single.bitPattern == Float.nan.bitPattern else { throw corrupt("another NaN than the one") }
      return .float(Double(single))
    case 27:
      // Only what no f32 holds exactly.
      let double = Double(bitPattern: try uint(8))
      guard !double.isNaN, Float(exactly: double) == nil else { throw corrupt("an f64 that fits an f32") }
      return .float(double)
    default: throw corrupt("CBOR simple value \(info) isn't used")
    }
  }

  /// An item's argument, in the shortest form that holds it.
  private mutating func argument(_ info: UInt8) throws -> UInt64 {
    let (value, least): (UInt64, UInt64) = switch info {
    case ..<24: (UInt64(info), 0)
    case 24: (try uint(1), 24)
    case 25: (try uint(2), 0x100)
    case 26: (try uint(4), 0x1_0000)
    case 27: (try uint(8), 0x1_0000_0000)
    default: throw corrupt("CBOR length \(info) isn't allowed")
    }
    guard value >= least else { throw corrupt("an integer longer than it needs to be") }
    return value
  }

  /// A length that fits in what is left: every item takes at least a byte, so nothing larger can follow.
  private mutating func length(_ info: UInt8) throws -> Int {
    let count = try argument(info)
    guard count <= UInt64(bytes.count - offset) else { throw corrupt("length runs past the end") }
    return Int(count)
  }

  private mutating func uint(_ count: Int) throws -> UInt64 {
    try take(count).reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
  }

  private mutating func take(_ count: Int) throws -> ArraySlice<UInt8> {
    guard count <= bytes.count - offset else { throw corrupt("truncated") }
    defer { offset += count }
    return bytes[offset..<(offset + count)]
  }
}

private struct Reader: Decoder {
  let value: CBORValue
  let log: Log
  var codingPath: [any CodingKey] { [] }
  var userInfo: [CodingUserInfoKey: Any] { [:] }

  func container<Key: CodingKey>(keyedBy _: Key.Type) throws -> KeyedDecodingContainer<Key> {
    guard case .map(let entries) = value else { throw mismatch(Key.self) }
    let map = MapState(entries)
    log.maps.append(map)
    return KeyedDecodingContainer(KeyedReader<Key>(map: map, log: log))
  }

  func unkeyedContainer() throws -> any UnkeyedDecodingContainer {
    guard case .array(let items) = value else { throw mismatch([CBORValue].self) }
    return UnkeyedReader(items: items, log: log)
  }

  func singleValueContainer() throws -> any SingleValueDecodingContainer {
    SingleReader(value: value, log: log)
  }
}

private struct KeyedReader<Key: CodingKey>: KeyedDecodingContainerProtocol {
  let map: MapState
  let log: Log
  var codingPath: [any CodingKey] { [] }
  var allKeys: [Key] { map.entries.keys.compactMap { Key(intValue: $0) } }

  func contains(_ key: Key) -> Bool {
    read(key) != nil
  }

  /// A field that is there is never nil: an absent one is left out, which `contains` says.
  func decodeNil(forKey key: Key) -> Bool {
    false
  }

  func decode(_ type: Bool.Type, forKey key: Key) throws -> Bool { try single(key).decode(type) }
  func decode(_ type: String.Type, forKey key: Key) throws -> String { try single(key).decode(type) }
  func decode(_ type: Double.Type, forKey key: Key) throws -> Double { try single(key).decode(type) }
  func decode(_ type: Float.Type, forKey key: Key) throws -> Float { try single(key).decode(type) }
  func decode(_ type: Int.Type, forKey key: Key) throws -> Int { try single(key).decode(type) }
  func decode(_ type: Int8.Type, forKey key: Key) throws -> Int8 { try single(key).decode(type) }
  func decode(_ type: Int16.Type, forKey key: Key) throws -> Int16 { try single(key).decode(type) }
  func decode(_ type: Int32.Type, forKey key: Key) throws -> Int32 { try single(key).decode(type) }
  func decode(_ type: Int64.Type, forKey key: Key) throws -> Int64 { try single(key).decode(type) }
  func decode(_ type: UInt.Type, forKey key: Key) throws -> UInt { try single(key).decode(type) }
  func decode(_ type: UInt8.Type, forKey key: Key) throws -> UInt8 { try single(key).decode(type) }
  func decode(_ type: UInt16.Type, forKey key: Key) throws -> UInt16 { try single(key).decode(type) }
  func decode(_ type: UInt32.Type, forKey key: Key) throws -> UInt32 { try single(key).decode(type) }
  func decode(_ type: UInt64.Type, forKey key: Key) throws -> UInt64 { try single(key).decode(type) }
  func decode<T: Decodable>(_ type: T.Type, forKey key: Key) throws -> T { try single(key).decode(type) }

  func nestedContainer<NestedKey: CodingKey>(keyedBy type: NestedKey.Type, forKey key: Key) throws -> KeyedDecodingContainer<NestedKey> {
    try Reader(value: value(key), log: log).container(keyedBy: type)
  }

  func nestedUnkeyedContainer(forKey key: Key) throws -> any UnkeyedDecodingContainer {
    try Reader(value: value(key), log: log).unkeyedContainer()
  }

  func superDecoder() throws -> any Decoder { fatalError("CBOR messages have no superclass decoding") }
  func superDecoder(forKey key: Key) throws -> any Decoder { fatalError("CBOR messages have no superclass decoding") }

  /// Reads the key as used, so the decoder knows it has a field behind it.
  private func read(_ key: Key) -> CBORValue? {
    let index = key.intValue!
    map.used.insert(index)
    return map.entries[index]
  }

  private func value(_ key: Key) throws -> CBORValue {
    guard let value = read(key) else {
      throw DecodingError.keyNotFound(key, .init(codingPath: [], debugDescription: "no value for \(key.stringValue)"))
    }
    return value
  }

  private func single(_ key: Key) throws -> SingleReader {
    SingleReader(value: try value(key), log: log)
  }
}

private struct UnkeyedReader: UnkeyedDecodingContainer {
  let items: [CBORValue]
  let log: Log
  private(set) var currentIndex = 0
  var codingPath: [any CodingKey] { [] }
  var count: Int? { items.count }
  var isAtEnd: Bool { currentIndex == items.count }

  mutating func decodeNil() -> Bool {
    false
  }

  mutating func decode(_ type: Bool.Type) throws -> Bool { try next().decode(type) }
  mutating func decode(_ type: String.Type) throws -> String { try next().decode(type) }
  mutating func decode(_ type: Double.Type) throws -> Double { try next().decode(type) }
  mutating func decode(_ type: Float.Type) throws -> Float { try next().decode(type) }
  mutating func decode(_ type: Int.Type) throws -> Int { try next().decode(type) }
  mutating func decode(_ type: Int8.Type) throws -> Int8 { try next().decode(type) }
  mutating func decode(_ type: Int16.Type) throws -> Int16 { try next().decode(type) }
  mutating func decode(_ type: Int32.Type) throws -> Int32 { try next().decode(type) }
  mutating func decode(_ type: Int64.Type) throws -> Int64 { try next().decode(type) }
  mutating func decode(_ type: UInt.Type) throws -> UInt { try next().decode(type) }
  mutating func decode(_ type: UInt8.Type) throws -> UInt8 { try next().decode(type) }
  mutating func decode(_ type: UInt16.Type) throws -> UInt16 { try next().decode(type) }
  mutating func decode(_ type: UInt32.Type) throws -> UInt32 { try next().decode(type) }
  mutating func decode(_ type: UInt64.Type) throws -> UInt64 { try next().decode(type) }
  mutating func decode<T: Decodable>(_ type: T.Type) throws -> T { try next().decode(type) }

  mutating func nestedContainer<NestedKey: CodingKey>(keyedBy type: NestedKey.Type) throws -> KeyedDecodingContainer<NestedKey> {
    try Reader(value: next().value, log: log).container(keyedBy: type)
  }

  mutating func nestedUnkeyedContainer() throws -> any UnkeyedDecodingContainer {
    try Reader(value: next().value, log: log).unkeyedContainer()
  }

  mutating func superDecoder() throws -> any Decoder { fatalError("CBOR messages have no superclass decoding") }

  private mutating func next() throws -> SingleReader {
    guard !isAtEnd else { throw corrupt("array ends") }
    defer { currentIndex += 1 }
    return SingleReader(value: items[currentIndex], log: log)
  }
}

private struct SingleReader: SingleValueDecodingContainer {
  let value: CBORValue
  let log: Log
  var codingPath: [any CodingKey] { [] }

  func decodeNil() -> Bool { false }

  func decode(_ type: Bool.Type) throws -> Bool {
    guard case .bool(let bool) = value else { throw mismatch(type) }
    return bool
  }

  func decode(_ type: String.Type) throws -> String {
    guard case .text(let text) = value else { throw mismatch(type) }
    return text
  }

  /// A float is a float item: an integer doesn't stand in for one.
  func decode(_ type: Double.Type) throws -> Double {
    guard case .float(let double) = value else { throw mismatch(type) }
    return double
  }

  func decode(_ type: Float.Type) throws -> Float {
    let double = try decode(Double.self)
    guard let single = double.isNaN ? Float.nan : Float(exactly: double) else { throw mismatch(type) }
    return single
  }
  func decode(_ type: Int.Type) throws -> Int { try integer(type) }
  func decode(_ type: Int8.Type) throws -> Int8 { try integer(type) }
  func decode(_ type: Int16.Type) throws -> Int16 { try integer(type) }
  func decode(_ type: Int32.Type) throws -> Int32 { try integer(type) }
  func decode(_ type: Int64.Type) throws -> Int64 { try integer(type) }
  func decode(_ type: UInt.Type) throws -> UInt { try integer(type) }
  func decode(_ type: UInt8.Type) throws -> UInt8 { try integer(type) }
  func decode(_ type: UInt16.Type) throws -> UInt16 { try integer(type) }
  func decode(_ type: UInt32.Type) throws -> UInt32 { try integer(type) }
  func decode(_ type: UInt64.Type) throws -> UInt64 { try integer(type) }

  /// Data is a byte string; everything else decodes through its own `Decodable`, which comes back here for its scalars.
  func decode<T: Decodable>(_ type: T.Type) throws -> T {
    if type == Data.self {
      guard case .bytes(let data) = value, let typed = data as? T else { throw mismatch(type) }
      return typed
    }
    return try T(from: Reader(value: value, log: log))
  }

  private func integer<I: FixedWidthInteger>(_ type: I.Type) throws -> I {
    let exact: I?
    switch value {
    case .unsigned(let unsigned): exact = I(exactly: unsigned)
    case .negative(let negative): exact = negative < UInt64(Int64.max) ? I(exactly: -1 - Int64(negative)) : nil
    default: throw mismatch(type)
    }
    guard let exact else { throw mismatch(type) }
    return exact
  }
}
