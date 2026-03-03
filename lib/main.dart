import 'package:flutter/material.dart';
import 'home_screen.dart';

void main() {
  runApp(const MyApp());
}

class MyApp extends StatelessWidget {
  const MyApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'IoT',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        colorScheme: ColorScheme.fromSeed(seedColor: const Color(0xFF4B4FA3)),
      ),
      initialRoute: '/home',
      routes: {
        '/home': (context) => HomeScreen(),
        // '/login':         (context) => LoginScreen(),
        // '/profile':       (context) => ProfileScreen(),
        // '/my-channels':   (context) => MyChannelsScreen(),
        // '/channel-home':  (context) => ChannelHomeScreen(),
        // '/mode-settings': (context) => ModeSettingsScreen(),
        // '/add-channel-qr':(context) => AddChannelQrScreen(),
      },
    );
  }
}