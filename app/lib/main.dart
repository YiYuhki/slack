import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';

import 'screens/home.dart';
import 'screens/welcome.dart';
import 'store.dart';
import 'theme.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(MaruApp(store: Store()..boot()));
}

class MaruApp extends StatefulWidget {
  const MaruApp({super.key, required this.store});
  final Store store;

  @override
  State<MaruApp> createState() => _MaruAppState();
}

class _MaruAppState extends State<MaruApp> {
  final _messenger = GlobalKey<ScaffoldMessengerState>();

  @override
  void initState() {
    super.initState();
    widget.store.notices.stream.listen((text) {
      _messenger.currentState
        ?..hideCurrentSnackBar()
        ..showSnackBar(
          SnackBar(content: Text(text, maxLines: 2, overflow: TextOverflow.ellipsis)),
        );
    });
  }

  @override
  Widget build(BuildContext context) => ChangeNotifierProvider.value(
    value: widget.store,
    child: MaterialApp(
      title: '마루',
      debugShowCheckedModeBanner: false,
      locale: const Locale('ko'),
      supportedLocales: const [Locale('ko')],
      localizationsDelegates: GlobalMaterialLocalizations.delegates,
      scaffoldMessengerKey: _messenger,
      theme: maruTheme(Brightness.light),
      darkTheme: maruTheme(Brightness.dark),
      home: Consumer<Store>(
        builder: (_, s, _) => switch (s) {
          Store(booting: true) => const Scaffold(
            body: Center(child: CircularProgressIndicator()),
          ),
          Store(offline: true) => const OfflineScreen(),
          Store(me: null) => const SignInScreen(),
          Store(workspace: null) => const WorkspaceSetupScreen(),
          _ => const HomeScreen(),
        },
      ),
    ),
  );
}
