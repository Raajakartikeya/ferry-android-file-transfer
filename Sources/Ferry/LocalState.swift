import SwiftUI

/// Same as SwiftUI's `@State`. In recent SDKs `@State` is a macro whose plugin ships only with Xcode;
/// this wrapper lets the app build with just the Command Line Tools.
@propertyWrapper
struct LocalState<Value>: DynamicProperty {
    private var storage: State<Value>
    init(wrappedValue: Value) { storage = State(initialValue: wrappedValue) }
    var wrappedValue: Value {
        get { storage.wrappedValue }
        nonmutating set { storage.wrappedValue = newValue }
    }
    var projectedValue: Binding<Value> { storage.projectedValue }
}
