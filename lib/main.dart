import 'package:material_ui/material_ui.dart';

import 'services/receiver_service.dart';
import 'ui/receiver_home_page.dart';

void main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await initReceiverService();
  runApp(const MaterialApp(home: ReceiverHomePage()));
}
