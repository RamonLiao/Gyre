/// Interface stub — see Move.toml. Mirrors deepbook_margin::margin_registry just enough
/// for the iron_bank adapter to name `&MarginRegistry`. Real abilities: `key` only.
module deepbook_margin::margin_registry;

public struct MarginRegistry has key {
    id: UID,
}
