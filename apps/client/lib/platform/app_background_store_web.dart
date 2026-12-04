import 'app_background_store.dart';

/// Browsers can neither run in the background nor start with the system;
/// nothing is stored.
AppBackgroundStore createStore() => MemoryAppBackgroundStore(device: null);

AppBackgroundResidentSlot createResidentSlot() => const FreeResidentSlot();
