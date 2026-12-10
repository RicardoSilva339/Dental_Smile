import 'dart:io';
import 'package:hive_flutter/hive_flutter.dart';
import 'package:dental_smile/api_service.dart';

class SmileService {
  static const String baseUrl = ApiService.baseUrl;

  /// Redireciona para o ApiService.processSmile atual (com apiKey, deviceId e JSON)
  static Future<File?> processSmile({
    required File imageFile,
    required String colorCode, // 'BL1', 'BL2', 'BL3', 'BL4'
  }) async {
    final String apiKey = Hive.isBoxOpen('box_usuario')
        ? (Hive.box('box_usuario').get('email', defaultValue: '') as String)
        : '';

    final resultado = await ApiService.processSmile(
      imageFile: imageFile,
      color: colorCode,
      apiKey: apiKey,
      deviceId: '',
    );

    if (resultado['success'] == true && resultado['imagePath'] != null) {
      return File(resultado['imagePath']);
    }
    return null;
  }
}