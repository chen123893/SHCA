import 'dart:math' as math;
import 'dart:ui';

import 'package:google_mlkit_text_recognition/google_mlkit_text_recognition.dart';
import 'package:image/image.dart' as img;

typedef MedicationLabelRegions = ({
  Rect? name,
  Rect? quantity,
  Rect? frequency,
  String? checkedMeal,
  bool finishChecked,
  bool checkboxForm,
});

// Match printed field labels and use their positions to locate handwritten
// values. All distances scale with the printed form, independent of the photo
// size or the placement of the bag in the photo.
MedicationLabelRegions medicationLabelRegions(
  RecognizedText ocr,
  img.Image photo,
) {
  final lines = ocr.blocks.expand((block) => block.lines);

  Rect? anchor(String pattern) {
    final expression = RegExp(pattern, caseSensitive: false);
    for (final line in lines) {
      final elements = line.elements;
      final text = elements.map((element) => element.text).join(' ');
      final match = expression.firstMatch(text);
      if (match != null) {
        Rect? bounds;
        var start = 0;
        for (final element in elements) {
          final end = start + element.text.length;
          if (start < match.end && end > match.start) {
            bounds =
                bounds?.expandToInclude(element.boundingBox) ??
                element.boundingBox;
          }
          start = end + 1;
        }
        if (bounds != null && !bounds.isEmpty) return bounds;
      }
      if (expression.hasMatch(line.text) && !line.boundingBox.isEmpty) {
        return line.boundingBox;
      }
    }
    return null;
  }

  final name = anchor(r'\bnama\s+ubat\b');
  final indication = anchor(r'\b(?:indikasi|indication)\b');
  final daily = anchor(r'\bkal[i1l]\s+sehari\b');
  if (name != null && indication != null) {
    final scale = indication.left - name.left;
    if (scale >= 6 * name.height &&
        (name.center.dy - indication.center.dy).abs() < .12 * scale) {
      final before = anchor(r'\b(?:sebelum\s+makan|before\s+food)\b');
      final after = anchor(r'\b(?:selepas\s+makan|after\s+food)\b');
      final finish = anchor(r'\b(?:habiskan|to\s+finish)\b');
      final pill = anchor(r'\bbi[jil1]?[i1]\b');
      final hourly = anchor(r'\b(?:jam|hourly)\b');

      bool hasTick(Rect label) => _hasPenInk(
        photo,
        Rect.fromLTRB(
          label.left - .106 * scale,
          label.center.dy - .028 * scale,
          label.left - .024 * scale,
          label.center.dy + .067 * scale,
        ),
      );

      bool circled(Rect label) => _hasPenInk(
        photo,
        Rect.fromLTRB(
          label.left - .032 * scale,
          label.center.dy - .068 * scale,
          label.left + .107 * scale,
          label.center.dy + .076 * scale,
        ),
      );

      final mealColumn =
          before != null &&
          after != null &&
          (before.left - after.left).abs() < .07 * scale &&
          after.center.dy - before.center.dy > .07 * scale;
      final beforeChecked = mealColumn && hasTick(before);
      final afterChecked = mealColumn && hasTick(after);
      final pillSelected = pill != null && circled(pill);
      final dailySelected =
          daily != null &&
          hourly != null &&
          hourly.center.dy - daily.center.dy > .08 * scale &&
          circled(daily) &&
          !circled(hourly);

      Rect valueBox(Rect label) => Rect.fromLTRB(
        label.left - .109 * scale,
        label.center.dy + .028 * scale,
        label.left - .029 * scale,
        label.center.dy + .171 * scale,
      );

      return (
        name: Rect.fromLTRB(
          name.left,
          name.bottom + .10 * name.height,
          indication.left - .05 * scale,
          name.bottom + .18 * scale,
        ),
        quantity: pillSelected ? valueBox(pill) : null,
        frequency: dailySelected ? valueBox(daily) : null,
        checkedMeal: beforeChecked == afterChecked
            ? null
            : beforeChecked
            ? 'Before Food'
            : 'After Food',
        finishChecked: finish != null && hasTick(finish),
        checkboxForm: true,
      );
    }
  }

  final take = anchor(r'\bmakan\s*[/|]?\s*minum\b');
  final shake = anchor(r'\bgoncang\s+sebelum\s+minum\b');
  if (take != null && daily != null && shake != null) {
    final scale = daily.left - take.left;
    if (scale >= 3 * take.width &&
        (daily.center.dy - take.center.dy).abs() < .08 * scale &&
        shake.top - take.bottom > .12 * scale &&
        shake.top - take.bottom < .40 * scale) {
      final price = anchor(r'\bRM\b');
      return (
        name: Rect.fromLTRB(
          take.left,
          shake.top - .135 * scale,
          price != null && (price.center.dy - shake.top).abs() < .13 * scale
              ? price.left
              : daily.left - .15 * scale,
          shake.top + .007 * scale,
        ),
        quantity: Rect.fromLTRB(
          take.right + .031 * scale,
          take.center.dy,
          take.right + .31 * scale,
          take.center.dy + .081 * scale,
        ),
        frequency: Rect.fromLTRB(
          daily.left - .265 * scale,
          daily.center.dy - .014 * scale,
          daily.left - .135 * scale,
          daily.center.dy + .080 * scale,
        ),
        checkedMeal: null,
        finishChecked: false,
        checkboxForm: false,
      );
    }
  }
  return (
    name: null,
    quantity: null,
    frequency: null,
    checkedMeal: null,
    finishChecked: false,
    checkboxForm: false,
  );
}

Rect _imageBounds(img.Image photo) =>
    Rect.fromLTWH(0, 0, photo.width.toDouble(), photo.height.toDouble());

bool _isBlueInk(img.Pixel pixel) =>
    pixel.bNormalized - pixel.rNormalized > .075 &&
    pixel.bNormalized - pixel.gNormalized > .055;

// Printed borders and text do not count as marks. Look for a pen stroke
// spanning part of the box, with enough coloured pixels to exclude speckling.
bool _hasPenInk(img.Image photo, Rect area) {
  final region = _imageBounds(photo).intersect(area);
  if (region.width < 6 || region.height < 6) return false;
  var count = 0;
  var left = region.right;
  var right = region.left;
  var top = region.bottom;
  var bottom = region.top;
  for (var y = region.top.ceil(); y < region.bottom.floor(); y++) {
    for (var x = region.left.ceil(); x < region.right.floor(); x++) {
      if (!_isBlueInk(photo.getPixel(x, y))) continue;
      count++;
      left = math.min(left, x.toDouble());
      right = math.max(right, x.toDouble());
      top = math.min(top, y.toDouble());
      bottom = math.max(bottom, y.toDouble());
    }
  }
  return count >= region.width * region.height * .019 &&
      right - left >= region.width * .12 &&
      bottom - top >= region.height * .30;
}

img.Image? prepareMedicationLabelCrop(
  img.Image photo,
  Rect area, {
  bool penOnly = false,
  bool numberBox = false,
}) {
  final region = _imageBounds(photo).intersect(area);
  if (region.width < 6 || region.height < 6) return null;
  var crop = img.copyCrop(
    photo,
    x: region.left.ceil(),
    y: region.top.ceil(),
    width: region.right.floor() - region.left.ceil(),
    height: region.bottom.floor() - region.top.ceil(),
  );
  // Use the box's paper colour as white so faint marks survive in shadows.
  final whitePoint = numberBox && !penOnly ? _medianLuminance(crop) : .65;
  final contrast = numberBox ? 6 : 2.8;
  var left = crop.width;
  var right = 0;
  var top = crop.height;
  var bottom = 0;
  for (final pixel in crop) {
    if (penOnly && !_isBlueInk(pixel)) {
      pixel.setRgb(255, 255, 255);
      continue;
    }
    final grey =
        ((1 + (pixel.luminanceNormalized - whitePoint) * contrast) * 255)
            .round()
            .clamp(0, 255);
    if (grey < 140) {
      left = math.min(left, pixel.x);
      right = math.max(right, pixel.x);
      top = math.min(top, pixel.y);
      bottom = math.max(bottom, pixel.y);
    }
    pixel.setRgb(grey, grey, grey);
  }
  // Tighten a handwritten crop so the recognizer sees the full word or
  // numeral at a useful size even when most of the field is blank.
  if (penOnly || numberBox) {
    if (right - left < 2 || bottom - top < 5) return null;
    crop = img.copyCrop(
      crop,
      x: left,
      y: top,
      width: right - left + 1,
      height: bottom - top + 1,
    );
  }
  final enlarged = img.copyResize(
    crop,
    width: math.min(2400, crop.width * 3),
    interpolation: img.Interpolation.cubic,
  );
  final padded = img.Image(
    width: enlarged.width + 48,
    height: enlarged.height + 48,
    numChannels: 3,
  );
  img.fill(padded, color: img.ColorRgb8(255, 255, 255));
  return img.compositeImage(padded, enlarged, dstX: 24, dstY: 24);
}

double _medianLuminance(img.Image crop) {
  final levels = List<int>.filled(256, 0);
  for (final pixel in crop) {
    levels[(pixel.luminanceNormalized * 255).round().clamp(0, 255)]++;
  }
  var count = 0;
  for (var level = 0; level < levels.length; level++) {
    count += levels[level];
    if (count * 2 >= crop.width * crop.height) return level / 255;
  }
  return 1;
}
