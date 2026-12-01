import 'dart:convert';
import 'dart:io';
import 'dart:ui' show Rect;

import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart' show PlatformException;
import 'package:google_mlkit_text_recognition/google_mlkit_text_recognition.dart';
import 'package:http/http.dart' as http;
import 'package:http_parser/http_parser.dart';
import 'package:image/image.dart' as img;
import 'package:image_picker/image_picker.dart';
import 'package:shca/services/medication_label_photo.dart';
import 'package:shca/services/medication_service.dart'
    show medicationQuantityFromText;

const String medicationImageUserAgent = 'SHCA-Mobile/1.0';

class MedicationImageException implements Exception {
  const MedicationImageException(this.message);

  final String message;

  // Use the saved message when showing this error.
  @override
  String toString() => message;
}

class MedicationImageRequest {
  const MedicationImageRequest({required this.uri, required this.headers});

  final Uri uri;
  final Map<String, String> headers;
}

/// Sends medicine-package photos only to the private SHCA Cloudflare Worker.
/// The Worker validates the Firebase ID token before reading or writing R2.
class MedicationImageStorageService {
  const MedicationImageStorageService({
    this.baseUrl = const String.fromEnvironment(
      'MEDICATION_IMAGE_API_URL',
      defaultValue:
          'https://shca-medication-images.shca-medication-images.workers.dev',
    ),
  });

  final String baseUrl;

  // Check whether the private image backend URL is available.
  bool get isConfigured => baseUrl.trim().isNotEmpty;

  // Upload the selected medicine photo under the elderly account.
  Future<String> upload({
    required XFile image,
    required String elderlyId,
    required String medicationId,
  }) async {
    final token = await _idToken();
    final bytes = await image.readAsBytes();
    final contentType = medicationImageContentType(
      declaredType: image.mimeType,
      filename: image.name,
      bytes: bytes,
    );
    final request = http.MultipartRequest('POST', _endpoint())
      ..headers['Authorization'] = 'Bearer $token'
      ..headers['User-Agent'] = medicationImageUserAgent
      ..headers['Accept'] = 'application/json'
      ..fields['elderlyId'] = elderlyId
      ..fields['medicationId'] = medicationId
      ..files.add(
        http.MultipartFile.fromBytes(
          'file',
          bytes,
          filename: image.name,
          contentType: MediaType.parse(contentType),
        ),
      );
    final streamed = await request.send();
    final response = await http.Response.fromStream(streamed);
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw MedicationImageException(
        _errorMessage(response.body, response.statusCode),
      );
    }
    final decoded = jsonDecode(response.body);
    final imageKey = decoded is Map<String, dynamic>
        ? decoded['imageKey'] as String?
        : null;
    if (imageKey == null || imageKey.trim().isEmpty) {
      throw const MedicationImageException(
        'The image service did not return a private image reference.',
      );
    }
    return imageKey;
  }

  // Create an authenticated request for a private medicine photo.
  Future<MedicationImageRequest> authorisedDownload({
    required String imageKey,
    required String elderlyId,
  }) async {
    final token = await _idToken();
    final uri = _endpoint().replace(
      queryParameters: <String, String>{
        'imageKey': imageKey,
        'elderlyId': elderlyId,
      },
    );
    return MedicationImageRequest(
      uri: uri,
      headers: <String, String>{
        'Authorization': 'Bearer $token',
        'User-Agent': medicationImageUserAgent,
      },
    );
  }

  // Delete a medicine photo that is no longer needed.
  Future<void> delete({
    required String imageKey,
    required String elderlyId,
  }) async {
    if (imageKey.trim().isEmpty) return;
    final token = await _idToken();
    final response = await http.delete(
      _endpoint().replace(
        queryParameters: <String, String>{
          'imageKey': imageKey,
          'elderlyId': elderlyId,
        },
      ),
      headers: <String, String>{
        'Authorization': 'Bearer $token',
        'User-Agent': medicationImageUserAgent,
        'Accept': 'application/json',
      },
    );
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw MedicationImageException(
        _errorMessage(response.body, response.statusCode),
      );
    }
  }

  // Build the backend URL for this request.
  Uri _endpoint() {
    if (!isConfigured) {
      throw const MedicationImageException(
        'Private medicine image storage is not configured.',
      );
    }
    final trimmed = baseUrl.trim().replaceAll(RegExp(r'/+$'), '');
    return Uri.parse('$trimmed/v1/medication-images');
  }

  // Get the Firebase token needed for private photo requests.
  Future<String> _idToken() async {
    final user = FirebaseAuth.instance.currentUser;
    if (user == null) {
      throw const MedicationImageException(
        'Please sign in again before accessing a medicine photo.',
      );
    }
    final token = await user.getIdToken();
    if (token == null || token.isEmpty) {
      throw const MedicationImageException(
        'A secure sign-in token could not be created.',
      );
    }
    return token;
  }

  // Read the backend's message when a photo request fails.
  String _errorMessage(String body, int statusCode) {
    try {
      final decoded = jsonDecode(body);
      final message = decoded is Map<String, dynamic>
          ? decoded['error'] as String?
          : null;
      if (message != null && message.trim().isNotEmpty) return message;
    } catch (_) {
      // Use the safe generic response below.
    }
    return 'Medicine photo request failed ($statusCode). Please try again.';
  }
}

// Choose a supported image MIME type for the upload.
@visibleForTesting
String medicationImageContentType({
  String? declaredType,
  required String filename,
  Uint8List? bytes,
}) {
  final normalized = declaredType?.trim().toLowerCase();
  if (normalized == 'image/jpeg' ||
      normalized == 'image/png' ||
      normalized == 'image/webp') {
    return normalized!;
  }
  if (bytes != null) {
    if (bytes.length >= 3 &&
        bytes[0] == 0xFF &&
        bytes[1] == 0xD8 &&
        bytes[2] == 0xFF) {
      return 'image/jpeg';
    }
    if (bytes.length >= 8 &&
        bytes[0] == 0x89 &&
        bytes[1] == 0x50 &&
        bytes[2] == 0x4E &&
        bytes[3] == 0x47) {
      return 'image/png';
    }
    if (bytes.length >= 12 &&
        String.fromCharCodes(bytes.sublist(0, 4)) == 'RIFF' &&
        String.fromCharCodes(bytes.sublist(8, 12)) == 'WEBP') {
      return 'image/webp';
    }
  }
  final extension = filename.toLowerCase().split('.').last;
  return switch (extension) {
    'jpg' || 'jpeg' => 'image/jpeg',
    'png' => 'image/png',
    'webp' => 'image/webp',
    _ => throw const MedicationImageException(
      'Use a JPEG, PNG, or WebP medicine photo.',
    ),
  };
}

class MedicationTextRecognitionService {
  const MedicationTextRecognitionService();

  Future<MedicationPackageScan> recognise(XFile image) async {
    final recognizer = TextRecognizer(script: TextRecognitionScript.latin);
    try {
      final result = await recognizer.processImage(
        InputImage.fromFilePath(image.path),
      );
      final rawText = result.text.trim();
      final basic = medicationSuggestionsFromText(rawText);
      final photo = await compute(_decodeLabelPhoto, await image.readAsBytes());
      if (photo == null) return (text: rawText, suggestions: basic);

      final regions = medicationLabelRegions(result, photo);
      if (regions.name == null && basic.name != null) {
        return (text: rawText, suggestions: basic);
      }

      final directory = await Directory.systemTemp.createTemp('shca_label_');
      try {
        final file = File('${directory.path}/crop.png');
        final crops = await compute(_prepareLabelCrops, (photo, regions));
        final reads = <String, String>{};
        for (final entry in crops.entries) {
          await file.writeAsBytes(entry.value, flush: true);
          try {
            final read = await recognizer.processImage(
              InputImage.fromFilePath(file.path),
            );
            reads[entry.key] = read.text.trim();
          } on PlatformException {
            // The original read and the remaining fields are still available.
          }
        }
        return (
          text: {
            if (rawText.isNotEmpty) rawText,
            if (reads['name']?.isNotEmpty == true) reads['name']!,
            if (reads['enhanced']?.isNotEmpty == true && rawText.isEmpty)
              reads['enhanced']!,
          }.join('\n'),
          suggestions: medicationSuggestionsFromText(
            rawText.isEmpty ? reads['enhanced'] ?? '' : rawText,
            nameFromField: reads['name'],
            quantityFromField: _readBoxNumber(reads['quantity'], maxValue: 99),
            frequencyFromField: _readBoxNumber(
              reads['frequency'],
              maxValue: 24,
            ),
            checkedMeal: regions.checkedMeal,
            finishChecked: regions.finishChecked,
            checkboxForm: regions.checkboxForm,
            hasQuantityBox: regions.quantity != null,
            hasFrequencyBox: regions.frequency != null,
            fallbackName: reads['enhanced'] == null
                ? null
                : medicationSuggestionsFromText(reads['enhanced']!).name,
          ),
        );
      } finally {
        await directory.delete(recursive: true);
      }
    } finally {
      await recognizer.close();
    }
  }
}

typedef MedicationPackageScan = ({
  String text,
  MedicationScanSuggestions suggestions,
});

img.Image? _decodeLabelPhoto(Uint8List bytes) {
  try {
    final photo = img.decodeImage(bytes);
    return photo == null
        ? null
        : img.bakeOrientation(photo).convert(numChannels: 3);
  } on img.ImageException {
    return null;
  }
}

Map<String, Uint8List> _prepareLabelCrops(
  (img.Image, MedicationLabelRegions) source,
) {
  final (photo, regions) = source;
  final crops = <String, Uint8List>{};
  void add(
    String field,
    Rect? area, {
    bool penOnly = false,
    bool numberBox = false,
  }) {
    if (area == null) return;
    final crop =
        prepareMedicationLabelCrop(
          photo,
          area,
          penOnly: penOnly,
          numberBox: numberBox,
        ) ??
        (penOnly && field == 'name'
            ? prepareMedicationLabelCrop(photo, area)
            : null);
    if (crop != null) crops[field] = img.encodePng(crop);
  }

  add('name', regions.name, penOnly: regions.checkboxForm);
  add(
    'quantity',
    regions.quantity,
    penOnly: regions.checkboxForm,
    numberBox: true,
  );
  add(
    'frequency',
    regions.frequency,
    penOnly: regions.checkboxForm,
    numberBox: true,
  );
  if (regions.name == null) {
    add(
      'enhanced',
      Rect.fromLTWH(0, 0, photo.width.toDouble(), photo.height.toDouble()),
    );
  }
  return crops;
}

int? _readBoxNumber(String? text, {required int maxValue}) {
  if (text == null || !RegExp(r'^[1-9]\d?$').hasMatch(text)) return null;
  final value = int.parse(text);
  return value <= maxValue ? value : null;
}

class MedicationScanSuggestions {
  const MedicationScanSuggestions({
    this.name,
    this.dose,
    this.instruction,
    this.category,
    this.quantity,
    this.reviewNotes = const [],
    this.visual = 'tablet',
  });

  final String? name;
  final String? dose;
  final String? instruction;
  final String? category;
  final int? quantity;
  final List<String> reviewNotes;
  final String visual;
}

/// Conservatively proposes editable fields from OCR text. It never saves or
/// interprets the raw scan as a medical instruction.
MedicationScanSuggestions medicationSuggestionsFromText(
  String rawText, {
  String? nameFromField,
  String? fallbackName,
  int? quantityFromField,
  int? frequencyFromField,
  String? checkedMeal,
  bool finishChecked = false,
  bool checkboxForm = false,
  bool hasQuantityBox = false,
  bool hasFrequencyBox = false,
}) {
  final lines = rawText
      .split(RegExp(r'[\r\n]+'))
      .map((line) => line.replaceAll(RegExp(r'\s+'), ' ').trim())
      .where((line) => line.isNotEmpty)
      .toList(growable: false);
  final searchable = lines.join(' ').toLowerCase();
  final reviewNotes = <String>{};
  final dosePattern = RegExp(
    r'\b(\d+(?:[.,]\d+)?|satu|dua|tiga|empat|lima|enam|tujuh|lapan|sembilan|sepuluh)\s*(mg|mcg|µg|g|ml|iu|tablet(?:s)?|capsule(?:s)?|pill(?:s)?|biji|pil|kapsul)\b',
    caseSensitive: false,
  );
  String? strength, quantityText;
  final quantities = <int>{?quantityFromField};
  for (final line in checkboxForm ? const <String>[] : lines) {
    for (final match in dosePattern.allMatches(line)) {
      // Never turn the denominator/end of a dose range into a whole dose.
      final prefix = line.substring(0, match.start);
      if (_ambiguousLabelAmountPrefix(prefix)) {
        reviewNotes.add(
          'The dose contains a fraction or range. Confirm it manually.',
        );
        continue;
      }
      final text = match.group(0)!.replaceAll(',', '.');
      final unit = match.group(2)!.toLowerCase();
      if (const {'mg', 'mcg', 'µg', 'g', 'ml', 'iu'}.contains(unit)) {
        strength ??= text;
      } else {
        final value = medicationQuantityFromText(text);
        if (value == null || value < 1 || value > 99) {
          reviewNotes.add('The dose quantity needs manual confirmation.');
        } else {
          quantities.add(value);
          quantityText ??= text;
        }
      }
    }
  }
  if (quantities.length > 1) {
    reviewNotes.add(
      'Several dose quantities were found. Confirm the quantity manually.',
    );
  }
  final quantity = quantities.length == 1 ? quantities.single : null;
  final dose = strength ?? (quantity != null ? quantityText : null);
  if ((hasQuantityBox || checkboxForm) && quantities.isEmpty) {
    reviewNotes.add('Check the quantity per dose on the label.');
  }
  if ((hasFrequencyBox || checkboxForm) && frequencyFromField == null) {
    reviewNotes.add('Check how often to take it on the label.');
  }

  final administrativeText = RegExp(
    r'\b(?:clinic|klinik|hospital|pharmacy|farmasi|patient|pesakit|prescription|doctor|doktor|dosage|expiry|batch|address|alamat|telephone|telefon|phone|date|tarikh|nama|jalan|taman|floor|penang|commercial|square|sdn|bhd|indication|indikasi)\b',
    caseSensitive: false,
  );
  final instructionText = RegExp(
    r'\b(?:take|before|after|food|meal|once|twice|times|daily|morning|night|makan|makanan|minum|sebelum|selepas|sesudah|lepas|bersama|semasa|kali|sehari|setiap|goncang|pagi|malam|bi[jil1]?[i1]|pil[lI]?|pills|kapsul|hourly|jam|habiskan|mengan?tuk|drowsiness)\b|\b(?:to\s+finish|bila\s+perlu|when\s+ne[cs]+essary|shake\s+well)\b',
    caseSensitive: false,
  );
  final genericLabelText = RegExp(
    r'^(?:controlled\s+medicine|medicine|medication|ubat|name|nama|directions?|instructions?|(?:m[l1]|mg|mcg|iu)(?:\s*[/|]\s*(?:m[l1]|mg|mcg|iu))*)$',
    caseSensitive: false,
  );
  final warningText = RegExp(
    r'\b(?:ubat\s+terkawal|controlled\s+(?:medicine|drug)|prescription\s+only|keep\s+out\s+of\s+reach)\b',
    caseSensitive: false,
  );
  final medicineNameLabel = RegExp(
    r'^\s*(?:(?:nama|name)\s+(?:ubat|medicine|medication|drug)|(?:ubat|medicine|medication|drug)\s+(?:nama|name))\s*[:\-]?\s*(.*)$',
    caseSensitive: false,
  );
  final likelyMedicineText = RegExp(
    r'\b(?:anti[\s-]*cholest(?:e)?rol|vitamin|paracetamol|metformin|amoxicillin|[a-z]+(?:formin|statin|sartan|pril|olol|cillin|cycline|mycin|azole|vir|gliptin|semide|dipine|coxib))\b',
    caseSensitive: false,
  );
  final antiCholesterol = RegExp(r'^ANTI-CHOLEST(?:E)?ROL$');

  // Remove label headings and prices from a possible medicine name.
  String cleanName(String value) {
    var cleaned = value
        .replaceFirst(
          RegExp(
            r'^\s*(?:(?:medicine|medication|product|drug|ubat)(?:\s+(?:name|nama))?|(?:name|nama)\s+(?:medicine|medication|product|drug|ubat))\b\s*[:\-]?\s*',
            caseSensitive: false,
          ),
          '',
        )
        .replaceFirst(
          RegExp(
            r'\s+(?:indication|indikasi)\s*[:\-].*$',
            caseSensitive: false,
          ),
          '',
        )
        // Malaysian clinic labels often have a separate price box marked RM
        // immediately after the handwritten medicine description.
        .replaceFirst(RegExp(r'\s+RM\b.*$', caseSensitive: false), '')
        .replaceAll(RegExp(r'^[\s:;,_|\[\]]+|[\s:;,_|\[\]]+$'), '')
        .replaceAll(RegExp(r'\s+'), ' ')
        .replaceAll(RegExp(r'\s*-\s*'), '-')
        .trim();

    // Correct only this complete handwritten description, never drug names,
    // strengths or quantities in general. It is a label description, not an
    // identification of a particular cholesterol medicine.
    final candidate = cleaned
        .toUpperCase()
        .replaceAll(r'$', 'S')
        .replaceAll(RegExp(r'[\s-]'), '')
        .replaceAll(RegExp(r'^[^A-Z0-9]+|[^A-Z0-9]+$'), '');
    final handwritten = RegExp(
      r'^AN[T7][I1L]CH[O0]LE[S5][T7](E?)R[O0][L14]?$',
    ).firstMatch(candidate);
    if (handwritten != null) {
      cleaned = handwritten.group(1) == 'E'
          ? 'ANTI-CHOLESTEROL'
          : 'ANTI-CHOLESTROL';
    }
    return cleaned;
  }

  // Reject instruction lines and rank the remaining medicine-name candidates.
  int? nameScore(String original) {
    final line = cleanName(original);
    if (line.length < 3 || line.length > 60) return null;
    if (administrativeText.hasMatch(line) ||
        instructionText.hasMatch(line) ||
        genericLabelText.hasMatch(line) ||
        warningText.hasMatch(line) ||
        dosePattern.hasMatch(line) ||
        !RegExp(r'[A-Za-z]').hasMatch(line)) {
      return null;
    }
    final letters = RegExp(r'[A-Za-z]').allMatches(line).length;
    final upper = RegExp(r'[A-Z]').allMatches(line).length;
    final digits = RegExp(r'\d').allMatches(line).length;
    if (letters < 3 || digits > letters) return null;
    var score = 0;
    if (likelyMedicineText.hasMatch(line)) score += 12;
    if (upper / letters >= .75) score += 4;
    if (line.split(' ').length <= 4) score += 2;
    if (digits == 0) score += 1;
    return score;
  }

  final fieldName = nameFromField?.replaceAll(RegExp(r'\s+'), ' ').trim();
  String? name = fieldName != null && nameScore(fieldName) != null
      ? cleanName(fieldName)
      : null;
  var bestNameScore = name == null ? -1 : 1000;
  // Pharmacy labels commonly identify the correct field as "Nama Ubat".
  // Prefer its inline value or a nearby following OCR line before applying
  // the generic visual-text heuristic. Plain "Nama" is deliberately excluded
  // because that row normally contains the patient's name.
  final nearbyLineLimit = checkboxForm ? 0 : 5;
  for (var index = 0; index < lines.length && name == null; index++) {
    final labelMatch = medicineNameLabel.firstMatch(lines[index]);
    if (labelMatch == null) continue;
    final nearby = <String>[
      if (labelMatch.group(1)?.trim().isNotEmpty == true)
        labelMatch.group(1)!.trim(),
      for (
        var next = index + 1;
        next < lines.length && next <= index + nearbyLineLimit;
        next++
      )
        lines[next],
    ];
    for (final candidate in nearby) {
      final score = nameScore(candidate);
      if (score == null) continue;
      name = cleanName(candidate);
      bestNameScore = score + 100;
      break;
    }
  }
  for (final line in lines) {
    final score = nameScore(line);
    if (checkboxForm && !likelyMedicineText.hasMatch(cleanName(line))) continue;
    if (score == null || score <= bestNameScore) continue;
    bestNameScore = score;
    name = cleanName(line);
  }
  for (var index = 0; index + 1 < lines.length; index++) {
    if (bestNameScore >= 100 ||
        !RegExp(
          r'^an[t7][i1l](?:\s|-|$)',
          caseSensitive: false,
        ).hasMatch(lines[index])) {
      continue;
    }
    final candidate = cleanName('${lines[index]} ${lines[index + 1]}');
    if (antiCholesterol.hasMatch(candidate)) {
      bestNameScore = 100;
      name = candidate;
    }
  }
  // A weak mixed-case line could be a patient's name or clinic slogan.
  // Returning no suggestion is safer than silently saving the wrong drug.
  if (bestNameScore < 3) name = null;
  name ??= fallbackName;

  final visual =
      RegExp(
            r'\b(?:syrup|sirap|suspension|suspensi|solution|larutan)\b',
          ).hasMatch(searchable) ||
          (strength != null &&
              RegExp(r'\bml\b', caseSensitive: false).hasMatch(strength))
      ? 'liquid'
      : RegExp(r'\b(?:capsules?|kapsul)\b').hasMatch(searchable)
      ? 'capsule'
      : searchable.contains('vitamin') ||
            searchable.contains('supplement') ||
            searchable.contains('suplemen')
      ? 'vitamin'
      : 'tablet';
  final instruction = _medicationLabelInstructions(
    lines.join('\n'),
    visual == 'liquid',
    reviewNotes,
    checkedMeal: checkedMeal,
    finishChecked: finishChecked,
    frequencyFromField: frequencyFromField,
    checkboxForm: checkboxForm,
    printedMealOptions: checkboxForm || (hasQuantityBox && hasFrequencyBox),
  );
  if (checkboxForm && name != null) {
    reviewNotes.add('Confirm the spelling of the handwritten medicine name.');
  }
  if (name != null && antiCholesterol.hasMatch(name)) {
    reviewNotes.add(
      'Check the handwritten description and confirm the exact medicine name.',
    );
  }

  final category = visual == 'vitamin'
      ? 'Supplement'
      : visual == 'liquid'
      ? 'Liquid medicine'
      : null;

  return MedicationScanSuggestions(
    name: name,
    dose: dose,
    instruction: instruction,
    category: category,
    quantity: quantity,
    reviewNotes: List.unmodifiable(reviewNotes),
    visual: visual,
  );
}

// Read English and Malay instructions, leaving uncertain choices for manual review.
String? _medicationLabelInstructions(
  String text,
  bool liquid,
  Set<String> notes, {
  required String? checkedMeal,
  required bool finishChecked,
  required int? frequencyFromField,
  required bool checkboxForm,
  required bool printedMealOptions,
}) {
  final lower = checkboxForm ? '' : text.toLowerCase();
  final meals = <String, String>{};
  // Capitalise the recognised instruction for display.
  String title(String value) => value
      .split(RegExp(r'\s+'))
      .map(
        (word) => word.isEmpty
            ? word
            : '${word[0].toUpperCase()}${word.substring(1)}',
      )
      .join(' ');
  // Flag instructions containing words such as jangan instead of assuming their meaning.
  bool negated(int start) {
    final prefix = lower.substring(0, start).split('\n').last;
    if (!RegExp(r'\b(?:jangan|tidak|not|without)\b').hasMatch(prefix)) {
      return false;
    }
    notes.add('A negated instruction was found. Confirm it manually.');
    return true;
  }

  // Collect matching meal instructions without using negated phrases.
  void meal(
    String kind,
    String pattern,
    String canonical, {
    bool english = false,
  }) {
    for (final match in RegExp(
      pattern,
      caseSensitive: false,
    ).allMatches(lower)) {
      if (negated(match.start)) continue;
      meals.putIfAbsent(
        kind,
        () => english ? title(match.group(0)!) : canonical,
      );
    }
  }

  meal(
    'before',
    r'\bbefore\s+(?:meals?|food|eating)\b',
    'Before Meal',
    english: true,
  );
  meal(
    'after',
    r'\bafter\s+(?:meals?|food|eating)\b',
    'After Meal',
    english: true,
  );
  meal(
    'with',
    r'\b(?:with\s+(?:food|meals?)|during\s+meals?)\b',
    'With Food',
    english: true,
  );
  meal('before', r'\bsebelum\s+(?:makan|makanan)\b', 'Before Meal');
  meal(
    'after',
    r'\b(?:selepas|sesudah|lepas)\s+(?:makan|makanan)\b',
    'After Meal',
  );
  meal(
    'with',
    r'\b(?:bersama(?:\s+dengan)?|semasa|ketika)\s+(?:makan|makanan)\b',
    'With Food',
  );
  final alternatives = RegExp(
    r'\b(?:sebelum\s*(?:/|atau)\s*(?:selepas|sesudah|lepas)|(?:selepas|sesudah|lepas)\s*(?:/|atau)\s*sebelum)\s+(?:makan|makanan)\b|\b(?:before\s*(?:/|or)\s*after|after\s*(?:/|or)\s*before)\s+(?:meals?|food|eating)\b',
  ).hasMatch(lower);
  final parts = <String>[];
  if (checkedMeal != null) {
    parts.add(checkedMeal);
  } else if (printedMealOptions || alternatives || meals.length > 1) {
    notes.add('The meal-timing selection was unclear. Check the label.');
  } else if (meals.isNotEmpty) {
    parts.add(meals.values.single);
  }

  const numbers = {
    'one': 1,
    'two': 2,
    'three': 3,
    'four': 4,
    'satu': 1,
    'dua': 2,
    'tiga': 3,
    'empat': 4,
  };
  final frequencies = <int>{?frequencyFromField};
  for (final match in RegExp(
    r'\b(?:once\s+daily|sekali\s+sehari)\b',
  ).allMatches(lower)) {
    if (!negated(match.start)) frequencies.add(1);
  }
  for (final match in RegExp(r'\btwice\s+daily\b').allMatches(lower)) {
    if (!negated(match.start)) frequencies.add(2);
  }
  for (final match in RegExp(
    r'\b(\d+|one|two|three|four|satu|dua|tiga|empat)\s*(?:kali|times?)\s*(?:sehari|daily|(?:a|per)\s+day)\b',
  ).allMatches(lower)) {
    if (negated(match.start)) continue;
    final prefix = lower.substring(0, match.start);
    if (_ambiguousLabelAmountPrefix(prefix)) {
      notes.add('A frequency range was found. Confirm it manually.');
      continue;
    }
    final number = int.tryParse(match.group(1)!) ?? numbers[match.group(1)!];
    if (number != null && number > 0 && number <= 24) frequencies.add(number);
  }
  // Preprinted alternatives such as "1 / 2 kali sehari" are not prescriptions.
  if (RegExp(
        r'\b(?:once|twice|\d+|satu|dua|tiga|empat|sekali)\s*(?:/|or|atau|[-–—])\s*(?:once|twice|\d+|satu|dua|tiga|empat|sekali)\s*(?:kali|times?)?\s*(?:daily|sehari|a\s+day)\b',
      ).hasMatch(lower) ||
      frequencies.length > 1) {
    notes.add(
      'Several daily-frequency options were found. Confirm them manually.',
    );
  } else if (frequencies.isNotEmpty) {
    final value = frequencies.single;
    parts.add(switch (value) {
      1 => 'Once Daily',
      2 => 'Twice Daily',
      3 => 'Three Times Daily',
      _ => '$value Times Daily',
    });
  } else if (RegExp(r'\b(?:every\s+day|setiap\s+hari)\b').hasMatch(lower)) {
    parts.add('Every Day');
  }
  if (RegExp(
    r'\b(?:at\s+night|pada\s+waktu\s+malam|waktu\s+malam)\b',
  ).hasMatch(lower)) {
    parts.add('At Night');
  }
  if (RegExp(
    r'\b(?:in\s+the\s+morning|pada\s+waktu\s+pagi|waktu\s+pagi)\b',
  ).hasMatch(lower)) {
    parts.add('In The Morning');
  }
  if (liquid &&
      RegExp(
        r'\bgoncang\s+(?:(?:dengan\s+)?baik\s+)?sebelum\s+(?:minum|guna|digunakan)\b',
      ).hasMatch(lower)) {
    parts.add('Shake Before Use');
  }
  if (finishChecked) parts.add('To Finish');
  return parts.isEmpty ? null : parts.toSet().join('; ');
}

// Check whether an amount is part of a range or alternative dose.
bool _ambiguousLabelAmountPrefix(String prefix) =>
    RegExp(
      r'(?:\d+(?:[.,]\d+)?|satu|dua|tiga|empat|lima|enam|tujuh|lapan|sembilan|sepuluh)\s*(?:/|[-–—]|to|hingga|atau|or)\s*$',
      caseSensitive: false,
    ).hasMatch(prefix) ||
    RegExp(r'[-–—/]\s*$').hasMatch(prefix);
