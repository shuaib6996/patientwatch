import 'dart:math';
import 'package:flutter/material.dart';
import 'models/pose.dart';

enum DetectedGesture {
  none,
  emergencyHelpWave,
  washroomRequest,
  waterRequest,
  blanketRequest,
  chestPainDistress,
}

class GestureResult {
  final DetectedGesture gesture;
  final String eventType;
  final String displayTitle;
  final String alertMessage;
  final bool isConfirmed;
  final bool isHolding;
  final double holdProgress;
  final String holdFeedbackText;
  final Color holdColor;

  const GestureResult({
    required this.gesture,
    required this.eventType,
    required this.displayTitle,
    required this.alertMessage,
    this.isConfirmed = false,
    this.isHolding = false,
    this.holdProgress = 0.0,
    this.holdFeedbackText = '',
    this.holdColor = Colors.orange,
  });

  static const empty = GestureResult(
    gesture: DetectedGesture.none,
    eventType: '',
    displayTitle: '',
    alertMessage: '',
    isConfirmed: false,
    isHolding: false,
    holdProgress: 0.0,
    holdFeedbackText: '',
    holdColor: Colors.grey,
  );
}

class GestureDetectionLogic {
  // Intentional hold durations required to prevent accidental triggers
  static const int holdDurationMs = 6000; // 6.0 seconds hold for Washroom (✌️ 2 fingers)
  static const int waterHoldDurationMs = 6000; // 6.0 seconds hold for ASL Water Sign
  static const int chestBothHandsHoldMs = 3000; // 3.0 seconds hold with BOTH hands on chest (Step 1)
  static const int chestStep2TimeoutMs = 8000; // 8.0 seconds timeout for Step 2 (3 fist clenches)
  static const int blanketHoldDurationMs = 6000; // 6.0 seconds hold with hands crossed on shoulders

  // Cooldowns per gesture to prevent spamming notifications
  final Map<DetectedGesture, DateTime> _lastTriggered = {};
  static const Duration _cooldown = Duration(seconds: 30);

  // Time accumulators for gestures requiring sustained hold
  DateTime? _waterGestureStart;
  DateTime? _washroomGestureStart;
  DateTime? _blanketGestureStart;

  // Chest Pain Distress tracking: 2-STAGE CLINICAL PROTOCOL
  // Step 1: BOTH HANDS placed on Chest for 3.0 seconds
  // Step 2: Raise 1 Hand and Clench Fist 3 times (3 baar muththi band) within 8.0s
  String _chestPainStage = "IDLE"; // "IDLE", "HOLD_BOTH_HANDS", "WAIT_RAISED_FIST"
  DateTime? _chestBothHandsStart;
  DateTime? _chestBothHandsSeen;
  DateTime? _chestStep2Deadline;
  int _chestFistCycles = 0;
  String _chestFistPhase = "WAIT_FIST"; // "WAIT_FIST", "WAIT_OPEN"
  DateTime? _chestFistPhaseTime;

  // Emergency Help tracking: 3 Open-Close cycles
  int _emergencyCycles = 0;
  String _emergencyPhase = "IDLE"; // "IDLE", "WAIT_CLOSE", "WAIT_OPEN"
  DateTime? _emergencyPhaseTime;
  DateTime? _emergencyStartTime;

  GestureResult detectGesture(Pose pose) {
    if (pose.landmarks.isEmpty) {
      _resetHoldTimers();
      return GestureResult.empty;
    }

    final now = DateTime.now();

    final leftShoulder = pose.landmarks[PoseLandmarkType.leftShoulder];
    final rightShoulder = pose.landmarks[PoseLandmarkType.rightShoulder];
    final leftElbow = pose.landmarks[PoseLandmarkType.leftElbow];
    final rightElbow = pose.landmarks[PoseLandmarkType.rightElbow];
    final leftWrist = pose.landmarks[PoseLandmarkType.leftWrist];
    final rightWrist = pose.landmarks[PoseLandmarkType.rightWrist];
    final leftHip = pose.landmarks[PoseLandmarkType.leftHip];
    final rightHip = pose.landmarks[PoseLandmarkType.rightHip];
    final leftIndex = pose.landmarks[PoseLandmarkType.leftIndex];
    final rightIndex = pose.landmarks[PoseLandmarkType.rightIndex];
    final leftPinky = pose.landmarks[PoseLandmarkType.leftPinky];
    final rightPinky = pose.landmarks[PoseLandmarkType.rightPinky];
    final leftThumb = pose.landmarks[PoseLandmarkType.leftThumb];
    final rightThumb = pose.landmarks[PoseLandmarkType.rightThumb];

    if (leftShoulder == null || rightShoulder == null) {
      _resetHoldTimers();
      return GestureResult.empty;
    }

    // Body scale reference metrics
    final shoulderWidth = (leftShoulder.x - rightShoulder.x).abs();
    if (shoulderWidth < 20) {
      _resetHoldTimers();
      return GestureResult.empty; // Person too small or invalid pose
    }

    final midShoulderX = (leftShoulder.x + rightShoulder.x) / 2.0;
    final midShoulderY = (leftShoulder.y + rightShoulder.y) / 2.0;

    double midHipX = midShoulderX;
    double midHipY = midShoulderY + shoulderWidth * 1.5;
    if (leftHip != null && rightHip != null) {
      midHipX = (leftHip.x + rightHip.x) / 2.0;
      midHipY = (leftHip.y + rightHip.y) / 2.0;
    }

    final chestX = midShoulderX;
    final chestY = midShoulderY + (midHipY - midShoulderY) * 0.35;

    // Hand shape classification (ASL Water Sign: 3 fingers up, thumb & pinky joined)
    final leftWaterSign = _isWaterSign(leftWrist, leftIndex, leftPinky, leftThumb, shoulderWidth);
    final rightWaterSign = _isWaterSign(rightWrist, rightIndex, rightPinky, rightThumb, shoulderWidth);
    final leftOpenPalm = _isOpenPalm(leftWrist, leftIndex, leftPinky, leftThumb, shoulderWidth);
    final rightOpenPalm = _isOpenPalm(rightWrist, rightIndex, rightPinky, rightThumb, shoulderWidth);
    final leftFist = _isFist(leftWrist, leftIndex, leftPinky, shoulderWidth) && !leftWaterSign;
    final rightFist = _isFist(rightWrist, rightIndex, rightPinky, shoulderWidth) && !rightWaterSign;
    final leftTwoFinger = _isTwoFinger(leftWrist, leftIndex, leftPinky, leftThumb, shoulderWidth);
    final rightTwoFinger = _isTwoFinger(rightWrist, rightIndex, rightPinky, rightThumb, shoulderWidth);

    bool isArmsCrossed = false;
    if (leftWrist != null && rightWrist != null) {
      final leftOnRightShoulder = _distance(leftWrist.x, leftWrist.y, rightShoulder.x, rightShoulder.y) < shoulderWidth * 0.45;
      final rightOnLeftShoulder = _distance(rightWrist.x, rightWrist.y, leftShoulder.x, leftShoulder.y) < shoulderWidth * 0.45;
      final wristsNearShoulderLevel = (leftWrist.y - rightShoulder.y).abs() < shoulderWidth * 0.40 &&
                                      (rightWrist.y - leftShoulder.y).abs() < shoulderWidth * 0.40;
      if (leftOnRightShoulder && rightOnLeftShoulder && wristsNearShoulderLevel) {
        isArmsCrossed = true;
      }
    }

    // -------------------------------------------------------------
    // 1. EMERGENCY HELP: 3 OPEN & CLOSE FIST CYCLES (🖐 -> ✊ -> 🖐 x3)
    // -------------------------------------------------------------
    if (!_isCoolingDown(DetectedGesture.emergencyHelpWave, now) && _chestPainStage == "IDLE") {
      final leftHandAboveHead = leftWrist != null && leftWrist.y < leftShoulder.y - (shoulderWidth * 0.15);
      final rightHandAboveHead = rightWrist != null && rightWrist.y < rightShoulder.y - (shoulderWidth * 0.15);

      if (leftHandAboveHead || rightHandAboveHead) {
        final isOpen = rightHandAboveHead ? rightOpenPalm : leftOpenPalm;
        final isFist = rightHandAboveHead ? rightFist : leftFist;

        // Reset if total interaction takes more than 10 seconds
        if (_emergencyStartTime != null && now.difference(_emergencyStartTime!).inMilliseconds > 10000) {
          _emergencyCycles = 0;
          _emergencyPhase = "IDLE";
          _emergencyStartTime = null;
        }

        final canShift = (_emergencyPhaseTime == null) || (now.difference(_emergencyPhaseTime!).inMilliseconds >= 120);

        if (_emergencyPhase == "IDLE") {
          if (isOpen) {
            _emergencyPhase = "WAIT_CLOSE";
            _emergencyPhaseTime = now;
            _emergencyStartTime = now;
            _emergencyCycles = 0;
          }
        } else if (_emergencyPhase == "WAIT_CLOSE") {
          if (isFist && canShift) {
            _emergencyPhase = "WAIT_OPEN";
            _emergencyPhaseTime = now;
          }
        } else if (_emergencyPhase == "WAIT_OPEN") {
          if (isOpen && canShift) {
            _emergencyCycles++;
            _emergencyPhaseTime = now;

            if (_emergencyCycles >= 3) {
              _emergencyCycles = 0;
              _emergencyPhase = "IDLE";
              _emergencyStartTime = null;
              _emergencyPhaseTime = null;
              _lastTriggered[DetectedGesture.emergencyHelpWave] = now;
              return const GestureResult(
                gesture: DetectedGesture.emergencyHelpWave,
                eventType: 'emergency_help_wave',
                displayTitle: '🚨 EMERGENCY HELP DETECTED',
                alertMessage: 'Patient opened and closed hand 3 times! Immediate emergency assistance requested.',
                isConfirmed: true,
                holdProgress: 1.0,
              );
            } else {
              _emergencyPhase = "WAIT_CLOSE";
            }
          }
        }

        if (_emergencyPhase != "IDLE") {
          final cycleProgress = (_emergencyCycles * 2 + (_emergencyPhase == "WAIT_OPEN" ? 1 : 0)) / 6.0;
          final titleMsg = _emergencyPhase == "WAIT_CLOSE"
              ? (_emergencyCycles == 0 ? "🖐 EMERGENCY: CLOSE FIST (0/3)" : "🚨 EMERGENCY: CLOSE FIST ($_emergencyCycles/3)")
              : "✊ NOW OPEN HAND (${_emergencyCycles + 1}/3)";

          return GestureResult(
            gesture: DetectedGesture.emergencyHelpWave,
            eventType: 'emergency_help_wave',
            displayTitle: titleMsg,
            alertMessage: '',
            isConfirmed: false,
            isHolding: true,
            holdProgress: cycleProgress.clamp(0.12, 1.0),
            holdFeedbackText: titleMsg,
            holdColor: Colors.red,
          );
        } else {
          return const GestureResult(
            gesture: DetectedGesture.emergencyHelpWave,
            eventType: 'emergency_help_wave',
            displayTitle: '🖐 HAND UP: Open & Close Fist 3x for Help',
            alertMessage: '',
            isConfirmed: false,
            isHolding: true,
            holdProgress: 0.08,
            holdFeedbackText: '🖐 HAND UP: Open & Close Fist 3 times for Emergency Help',
            holdColor: Colors.orange,
          );
        }
      } else {
        _emergencyCycles = 0;
        _emergencyPhase = "IDLE";
        _emergencyStartTime = null;
        _emergencyPhaseTime = null;
      }
    }

    // -------------------------------------------------------------
    // 2. CHEST PAIN DISTRESS: 2-STAGE CLINICAL VERIFICATION PROTOCOL
    //    Step 1: BOTH HANDS placed on Chest for 3.0 seconds
    //    Step 2: Raise 1 HAND and CLENCH FIST 3 times (3 baar muththi band)
    // -------------------------------------------------------------
    if (!_isCoolingDown(DetectedGesture.chestPainDistress, now) && !isArmsCrossed) {
      final chestDistThresh = shoulderWidth * 0.45;
      final leftOnChest = leftWrist != null && _distance(leftWrist.x, leftWrist.y, chestX, chestY) < chestDistThresh;
      final rightOnChest = rightWrist != null && _distance(rightWrist.x, rightWrist.y, chestX, chestY) < chestDistThresh;
      final bothOnChest = leftOnChest && rightOnChest;

      // --- STAGE 1: Both Hands on Chest (3.0s Hold) ---
      if (_chestPainStage == "IDLE") {
        if (bothOnChest) {
          _chestPainStage = "HOLD_BOTH_HANDS";
          _chestBothHandsStart = now;
          _chestBothHandsSeen = now;
        }
      }

      if (_chestPainStage == "HOLD_BOTH_HANDS") {
        if (bothOnChest) {
          _chestBothHandsSeen = now;
          final elapsed = now.difference(_chestBothHandsStart ?? now).inMilliseconds;
          if (elapsed < chestBothHandsHoldMs) {
            final elapsedSec = (elapsed / 1000.0).toStringAsFixed(1);
            final reqSec = (chestBothHandsHoldMs / 1000.0).toStringAsFixed(1);
            final progress = (elapsed / chestBothHandsHoldMs * 0.50).clamp(0.0, 0.50);
            return GestureResult(
              gesture: DetectedGesture.chestPainDistress,
              eventType: 'chest_pain_distress',
              displayTitle: '⚠️ CHEST PAIN (Step 1/2): Hold Both Hands on Chest ($elapsedSec s / ${reqSec}s)',
              alertMessage: '',
              isConfirmed: false,
              isHolding: true,
              holdProgress: progress,
              holdFeedbackText: '⚠️ CHEST PAIN (Step 1/2): Hold Both Hands on Chest ($elapsedSec s / ${reqSec}s)',
              holdColor: Colors.deepOrange,
            );
          } else {
            // Stage 1 Complete! Advance to Stage 2: Raise Hand & Clench Fist 3 Times
            _chestPainStage = "WAIT_RAISED_FIST";
            _chestStep2Deadline = now.add(const Duration(milliseconds: chestStep2TimeoutMs));
            _chestFistCycles = 0;
            _chestFistPhase = "WAIT_FIST";
            _chestFistPhaseTime = now;
            return const GestureResult(
              gesture: DetectedGesture.chestPainDistress,
              eventType: 'chest_pain_distress',
              displayTitle: '✊ CHEST PAIN (Step 2/2): Raise Hand & Clench Fist (0/3)',
              alertMessage: '',
              isConfirmed: false,
              isHolding: true,
              holdProgress: 0.50,
              holdFeedbackText: '✊ CHEST PAIN (Step 2/2): Raise Hand & Clench Fist 3 Times',
              holdColor: Colors.deepOrange,
            );
          }
        } else {
          // Grace window (750ms) for brief involuntary hand adjustments
          if (_chestBothHandsSeen == null || now.difference(_chestBothHandsSeen!).inMilliseconds > 750) {
            _chestPainStage = "IDLE";
            _chestBothHandsStart = null;
            _chestBothHandsSeen = null;
          } else {
            final elapsed = now.difference(_chestBothHandsStart ?? now).inMilliseconds;
            final elapsedSec = (elapsed / 1000.0).toStringAsFixed(1);
            final reqSec = (chestBothHandsHoldMs / 1000.0).toStringAsFixed(1);
            final progress = (elapsed / chestBothHandsHoldMs * 0.50).clamp(0.0, 0.50);
            return GestureResult(
              gesture: DetectedGesture.chestPainDistress,
              eventType: 'chest_pain_distress',
              displayTitle: '⚠️ CHEST PAIN (Step 1/2): Hold Both Hands on Chest ($elapsedSec s / ${reqSec}s)',
              alertMessage: '',
              isConfirmed: false,
              isHolding: true,
              holdProgress: progress,
              holdFeedbackText: '⚠️ CHEST PAIN (Step 1/2): Hold Both Hands on Chest ($elapsedSec s / ${reqSec}s)',
              holdColor: Colors.deepOrange,
            );
          }
        }
      } else if (_chestPainStage == "WAIT_RAISED_FIST") {
        // --- STAGE 2: Raise Hand & Clench Fist 3 Times (3 baar muththi band) ---
        if (_chestStep2Deadline != null && now.isAfter(_chestStep2Deadline!)) {
          // Timeout reached without completing 3 clenches -> Reset safely to IDLE
          _chestPainStage = "IDLE";
          _chestBothHandsStart = null;
          _chestBothHandsSeen = null;
          _chestStep2Deadline = null;
          _chestFistCycles = 0;
          _chestFistPhase = "WAIT_FIST";
        } else {
          final leftHandUp = leftWrist != null &&
              (leftWrist.y < midShoulderY - (shoulderWidth * 0.05) ||
                  (leftElbow != null && leftWrist.y < leftElbow.y - 25 && leftWrist.y < midShoulderY + 20));
          final rightHandUp = rightWrist != null &&
              (rightWrist.y < midShoulderY - (shoulderWidth * 0.05) ||
                  (rightElbow != null && rightWrist.y < rightElbow.y - 25 && rightWrist.y < midShoulderY + 20));

          if (rightHandUp || leftHandUp) {
            final isFist = rightHandUp ? rightFist : leftFist;
            final isOpen = rightHandUp ? rightOpenPalm : leftOpenPalm;
            final canShift = (_chestFistPhaseTime == null) ||
                (now.difference(_chestFistPhaseTime!).inMilliseconds >= 280);

            if (_chestFistPhase == "WAIT_FIST") {
              if (isFist && canShift) {
                _chestFistCycles++;
                _chestFistPhaseTime = now;

                if (_chestFistCycles >= 3) {
                  // 3 Fist Clenches Complete! Confirm CHEST PAIN DISTRESS!
                  _chestPainStage = "IDLE";
                  _chestBothHandsStart = null;
                  _chestBothHandsSeen = null;
                  _chestStep2Deadline = null;
                  _chestFistCycles = 0;
                  _chestFistPhase = "WAIT_FIST";
                  _lastTriggered[DetectedGesture.chestPainDistress] = now;
                  return const GestureResult(
                    gesture: DetectedGesture.chestPainDistress,
                    eventType: 'chest_pain_distress',
                    displayTitle: '⚠️ CHEST PAIN DISTRESS DETECTED',
                    alertMessage: 'Patient confirmed acute chest pain: Both hands on chest (3s) + 3 raised hand fist clenches.',
                    isConfirmed: true,
                    holdProgress: 1.0,
                  );
                } else {
                  _chestFistPhase = "WAIT_OPEN";
                }
              }
            } else if (_chestFistPhase == "WAIT_OPEN") {
              if (isOpen && canShift) {
                _chestFistPhase = "WAIT_FIST";
                _chestFistPhaseTime = now;
              }
            }

            final titleMsg = _chestFistPhase == "WAIT_FIST"
                ? "✊ CHEST PAIN (Step 2/2): CLENCH FIST ($_chestFistCycles/3)"
                : "🖐 CHEST PAIN (Step 2/2): OPEN HAND ($_chestFistCycles/3)";
            final cycleProg = (0.50 + (_chestFistCycles / 3.0) * 0.50).clamp(0.50, 1.0);

            return GestureResult(
              gesture: DetectedGesture.chestPainDistress,
              eventType: 'chest_pain_distress',
              displayTitle: titleMsg,
              alertMessage: '',
              isConfirmed: false,
              isHolding: true,
              holdProgress: cycleProg,
              holdFeedbackText: titleMsg,
              holdColor: Colors.deepOrange,
            );
          } else {
            // Hand not raised yet during Stage 2 - show countdown prompt
            final remainingMs = _chestStep2Deadline!.difference(now).inMilliseconds;
            final remainingSec = (remainingMs / 1000.0).clamp(0.0, 8.0).toStringAsFixed(1);
            return GestureResult(
              gesture: DetectedGesture.chestPainDistress,
              eventType: 'chest_pain_distress',
              displayTitle: '⚠️ CHEST PAIN (Step 2/2): Raise Hand & Clench Fist (${remainingSec}s)',
              alertMessage: '',
              isConfirmed: false,
              isHolding: true,
              holdProgress: 0.50,
              holdFeedbackText: '⚠️ CHEST PAIN (Step 2/2): Raise Hand & Clench Fist 3 Times (${remainingSec}s left)',
              holdColor: Colors.deepOrange,
            );
          }
        }
      }
    } else {
      if (_chestPainStage != "IDLE") {
        _chestPainStage = "IDLE";
        _chestBothHandsStart = null;
        _chestBothHandsSeen = null;
        _chestStep2Deadline = null;
        _chestFistCycles = 0;
        _chestFistPhase = "WAIT_FIST";
      }
    }


    // -------------------------------------------------------------
    // 3. WATER REQUEST (ASL 'W' Sign: 3 Fingers Up, Thumb & Pinky Joined) - 6s Hold
    // -------------------------------------------------------------
    if (!_isCoolingDown(DetectedGesture.waterRequest, now)) {
      if (_emergencyPhase != "IDLE" || _chestPainStage != "IDLE" || isArmsCrossed) {
        _waterGestureStart = null;
      } else {
        final rightWater = rightWaterSign && rightWrist != null && rightWrist.y < midHipY;
        final leftWater = leftWaterSign && leftWrist != null && leftWrist.y < midHipY;

        if (rightWater || leftWater) {
          _waterGestureStart ??= now;
          final elapsed = now.difference(_waterGestureStart!).inMilliseconds;
          final progress = (elapsed / waterHoldDurationMs).clamp(0.0, 1.0);

        if (elapsed >= waterHoldDurationMs) {
          _waterGestureStart = null;
          _lastTriggered[DetectedGesture.waterRequest] = now;
          return const GestureResult(
            gesture: DetectedGesture.waterRequest,
            eventType: 'water_request',
            displayTitle: '💧 WATER REQUESTED (ASL Sign)',
            alertMessage: 'Patient showed 3 fingers with thumb and pinky joined (ASL Water Sign) for 6 seconds.',
            isConfirmed: true,
            holdProgress: 1.0,
          );
        } else {
          final elapsedSec = (elapsed / 1000.0).toStringAsFixed(1);
          return GestureResult(
            gesture: DetectedGesture.waterRequest,
            eventType: 'water_request',
            displayTitle: '💧 WATER SIGN (Hold 6s: $elapsedSec s / 6.0s)',
            alertMessage: '',
            isConfirmed: false,
            isHolding: true,
            holdProgress: progress,
            holdFeedbackText: 'HOLD ($elapsedSec s / 6.0s): 💧 WATER REQUEST (ASL Sign)',
            holdColor: Colors.blue,
          );
        }
      } else {
        _waterGestureStart = null;
      }
    }
  }

    // -------------------------------------------------------------
    // 4. WASHROOM / TOILET REQUEST (✌️ 2 Fingers Only OR Pelvic Sign) - Priority: AMBER
    // -------------------------------------------------------------
    if (!_isCoolingDown(DetectedGesture.washroomRequest, now)) {
      // 2-Fingers Raised Sign (✌️ Index + Middle UP, pinky curled down)
      bool twoFingersRaised = false;
      if (rightWrist != null && rightElbow != null && rightWrist.y < rightShoulder.y && rightWrist.y < rightElbow.y) {
        if (rightTwoFinger && !rightOpenPalm) {
          twoFingersRaised = true;
        }
      }
      if (leftWrist != null && leftElbow != null && leftWrist.y < leftShoulder.y && leftWrist.y < leftElbow.y) {
        if (leftTwoFinger && !leftOpenPalm) {
          twoFingersRaised = true;
        }
      }

      // Hand on lower abdomen (pelvic area)
      bool handOnAbdomen = false;
      if (leftWrist != null) {
        final dist = _distance(leftWrist.x, leftWrist.y, midHipX, midHipY);
        if (dist < shoulderWidth * 0.4) handOnAbdomen = true;
      }
      if (rightWrist != null) {
        final dist = _distance(rightWrist.x, rightWrist.y, midHipX, midHipY);
        if (dist < shoulderWidth * 0.4) handOnAbdomen = true;
      }

      // CRITICAL GUARD: If ANY raised hand is an open palm (🖐), fist (✊), water sign, or active emergency/chest/blanket phase, STRICTLY CANCEL washroom!
      if ((rightWrist != null && rightWrist.y < rightShoulder.y && (rightOpenPalm || rightFist || rightWaterSign)) ||
          (leftWrist != null && leftWrist.y < leftShoulder.y && (leftOpenPalm || leftFist || leftWaterSign)) ||
          (_emergencyPhase != "IDLE" || _chestPainStage != "IDLE" || _blanketGestureStart != null)) {
        twoFingersRaised = false;
        handOnAbdomen = false;
        _washroomGestureStart = null;
      }

      if (twoFingersRaised || handOnAbdomen) {
        _washroomGestureStart ??= now;
        final elapsed = now.difference(_washroomGestureStart!).inMilliseconds;
        final progress = (elapsed / holdDurationMs).clamp(0.0, 1.0);

        if (elapsed >= holdDurationMs) {
          _washroomGestureStart = null;
          _lastTriggered[DetectedGesture.washroomRequest] = now;
          final desc = twoFingersRaised ? '2-finger sign' : 'pelvic sign';
          return GestureResult(
            gesture: DetectedGesture.washroomRequest,
            eventType: 'washroom_request',
            displayTitle: '🚻 WASHROOM ASSISTANCE REQUESTED',
            alertMessage: 'Patient showed $desc for 6 seconds. Toilet / washroom assistance needed.',
            isConfirmed: true,
            holdProgress: 1.0,
          );
        } else {
          final elapsedSec = (elapsed / 1000.0).toStringAsFixed(1);
          final desc = twoFingersRaised ? '✌️ 2 FINGERS' : 'PELVIC HAND';
          return GestureResult(
            gesture: DetectedGesture.washroomRequest,
            eventType: 'washroom_request',
            displayTitle: 'HOLDING: Washroom Request ($desc)',
            alertMessage: '',
            isConfirmed: false,
            isHolding: true,
            holdProgress: progress,
            holdFeedbackText: 'HOLD ($elapsedSec s / 6.0s): 🚻 WASHROOM REQUEST ($desc)',
            holdColor: Colors.amber.shade800,
          );
        }
      } else {
        _washroomGestureStart = null;
      }
    }

    // -------------------------------------------------------------
    // 5. BLANKET / COLD (Crossed Hands on Shoulders) - 6s Hold - Priority: TEAL
    // -------------------------------------------------------------
    if (!_isCoolingDown(DetectedGesture.blanketRequest, now)) {
      if (isArmsCrossed) {
        _blanketGestureStart ??= now;
        final elapsed = now.difference(_blanketGestureStart!).inMilliseconds;
        final progress = (elapsed / blanketHoldDurationMs).clamp(0.0, 1.0);

        if (elapsed >= blanketHoldDurationMs) {
          _blanketGestureStart = null;
          _lastTriggered[DetectedGesture.blanketRequest] = now;
          return const GestureResult(
            gesture: DetectedGesture.blanketRequest,
            eventType: 'blanket_request',
            displayTitle: '🛌 BLANKET / COLD ASSISTANCE',
            alertMessage: 'Patient crossed arms with hands on shoulders for 6 seconds (feels cold, blanket requested).',
            isConfirmed: true,
            holdProgress: 1.0,
          );
        } else {
          final elapsedSec = (elapsed / 1000.0).toStringAsFixed(1);
          return GestureResult(
            gesture: DetectedGesture.blanketRequest,
            eventType: 'blanket_request',
            displayTitle: '🛌 BLANKET / COLD (Hold 6s: $elapsedSec s / 6.0s)',
            alertMessage: '',
            isConfirmed: false,
            isHolding: true,
            holdProgress: progress,
            holdFeedbackText: 'HOLD ($elapsedSec s / 6.0s): 🛌 HANDS CROSSED ON SHOULDERS',
            holdColor: Colors.teal,
          );
        }
      } else {
        _blanketGestureStart = null;
      }
    }

    return GestureResult.empty;
  }

  void _resetHoldTimers() {
    _waterGestureStart = null;
    _washroomGestureStart = null;
    _blanketGestureStart = null;
    _chestPainStage = "IDLE";
    _chestBothHandsStart = null;
    _chestBothHandsSeen = null;
    _chestStep2Deadline = null;
    _chestFistCycles = 0;
    _chestFistPhase = "WAIT_FIST";
    _chestFistPhaseTime = null;
    _emergencyCycles = 0;
    _emergencyPhase = "IDLE";
    _emergencyPhaseTime = null;
    _emergencyStartTime = null;
  }

  bool _isCoolingDown(DetectedGesture gesture, DateTime now) {
    final lastTime = _lastTriggered[gesture];
    if (lastTime == null) return false;
    return now.difference(lastTime) < _cooldown;
  }

  double _distance(double x1, double y1, double x2, double y2) {
    return sqrt((x1 - x2) * (x1 - x2) + (y1 - y2) * (y1 - y2));
  }

  bool _isWaterSign(
    PoseLandmark? wrist,
    PoseLandmark? index,
    PoseLandmark? pinky,
    PoseLandmark? thumb,
    double shoulderWidth,
  ) {
    if (wrist == null || index == null) return false;
    final idxUp = index.y < wrist.y - (shoulderWidth * 0.10);
    if (!idxUp) return false;

    // In ASL 'W' / Water sign, thumb and pinky touch or join together
    if (thumb != null && pinky != null) {
      final thumbPinkyDist = _distance(thumb.x, thumb.y, pinky.x, pinky.y);
      if (thumbPinkyDist < shoulderWidth * 0.14) {
        return true;
      }
    }
    return false;
  }

  bool _isOpenPalm(
    PoseLandmark? wrist,
    PoseLandmark? index,
    PoseLandmark? pinky,
    PoseLandmark? thumb,
    double shoulderWidth,
  ) {
    if (wrist == null || index == null) return false;
    final idxUp = index.y < wrist.y - (shoulderWidth * 0.10);
    if (!idxUp) return false;

    // If thumb and pinky are joined, it is water sign, not open palm!
    if (thumb != null && pinky != null) {
      final thumbPinkyDist = _distance(thumb.x, thumb.y, pinky.x, pinky.y);
      if (thumbPinkyDist < shoulderWidth * 0.14) {
        return false;
      }
    }

    if (pinky != null) {
      final pinkyUp = pinky.y < wrist.y - (shoulderWidth * 0.08);
      final span = _distance(index.x, index.y, pinky.x, pinky.y);
      if (pinkyUp && span > (shoulderWidth * 0.15)) {
        return true;
      }
    }
    // If pinky is missing or low confidence, default to open palm so it won't be mistaken for 1-finger
    return true;
  }

  bool _isTwoFinger(
    PoseLandmark? wrist,
    PoseLandmark? index,
    PoseLandmark? pinky,
    PoseLandmark? thumb,
    double shoulderWidth,
  ) {
    if (wrist == null || index == null) return false;
    final idxDist = _distance(index.x, index.y, wrist.x, wrist.y);
    final idxUp = index.y < wrist.y - (shoulderWidth * 0.10);
    if (!idxUp) return false;

    // If thumb and pinky are touching, it is ASL water sign, not 2-finger!
    if (thumb != null && pinky != null) {
      final thumbPinkyDist = _distance(thumb.x, thumb.y, pinky.x, pinky.y);
      if (thumbPinkyDist < shoulderWidth * 0.14) {
        return false;
      }
    }

    // To confirm 2-finger (✌️), pinky MUST be visible and folded/curled near wrist
    if (pinky != null) {
      final pinkyDist = _distance(pinky.x, pinky.y, wrist.x, wrist.y);
      final pinkyUp = pinky.y < wrist.y - (shoulderWidth * 0.08);
      final span = _distance(index.x, index.y, pinky.x, pinky.y);

      // If pinky is clearly up and wide span, this is open hand, NOT two finger
      if (pinkyUp && span > (shoulderWidth * 0.15)) {
        return false;
      }

      // Two fingers: index is up, pinky is curled down
      if (!pinkyUp || pinkyDist < idxDist * 0.65 || span < (shoulderWidth * 0.12)) {
        return true;
      }
    }

    // If pinky is not detected, never assume two finger!
    return false;
  }

  bool _isFist(PoseLandmark? wrist, PoseLandmark? index, PoseLandmark? pinky, double shoulderWidth) {
    if (wrist == null) return false;
    final idxUp = index != null && (index.y < wrist.y - (shoulderWidth * 0.10));
    final pinkyUp = pinky != null && (pinky.y < wrist.y - (shoulderWidth * 0.08));

    // When all fingers are curled/contracted into fist
    if (!idxUp && !pinkyUp) {
      return true;
    }

    if (index != null) {
      final idxDist = _distance(index.x, index.y, wrist.x, wrist.y);
      if (idxDist < shoulderWidth * 0.15) {
        return true;
      }
    }
    return false;
  }
}
