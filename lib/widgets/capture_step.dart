import 'dart:async';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../providers/app_provider.dart';
import '../main.dart';
import 'native_camera_view.dart';
import 'hand_skeleton_painter.dart';

/// The five phases of the capture step state machine.
enum CaptureState { instruction, countdown, recording, processing, complete }

class CaptureStep extends StatefulWidget {
  final String gestureName;
  final String action;
  final VoidCallback onCaptureComplete;

  const CaptureStep({
    super.key,
    required this.gestureName,
    required this.action,
    required this.onCaptureComplete,
  });

  @override
  State<CaptureStep> createState() => _CaptureStepState();
}

class _CaptureStepState extends State<CaptureStep>
    with SingleTickerProviderStateMixin {
  CaptureState _state = CaptureState.instruction;
  int _countdown = 3;
  int _framesCaptured = 0;
  Timer? _countdownTimer;
  bool _trainingStarted = false;

  // Recording animation
  late AnimationController _progressCtrl;

  static const int _targetFrames = 200;
  static const Duration _recordingDuration = Duration(seconds: 4);

  // Status tracking for smart pause
  String _lastStatus = 'active';

  @override
  void initState() {
    super.initState();
    _progressCtrl = AnimationController(
      vsync: this,
      duration: _recordingDuration,
    );
  }

  @override
  void dispose() {
    _countdownTimer?.cancel();
    _progressCtrl.dispose();
    // Safety: stop training if we're disposed mid-recording
    if (_trainingStarted) {
      final provider = Provider.of<GestureProvider>(context, listen: false);
      provider.stopTraining();
    }
    super.dispose();
  }

  // ── 4-Phase Guided Instructions ─────────────────────────────────────────
  String get _instructionText {
    final val = _progressCtrl.value;
    if (val < 0.25) return 'Hold Steady in Center';
    if (val < 0.50) return 'Move Slightly Closer';
    if (val < 0.75) return 'Move Slightly Back';
    return 'Tilt Hand Left & Right';
  }

  Color get _phaseColor {
    final val = _progressCtrl.value;
    if (val < 0.25) return Colors.blueAccent;      // Phase 1
    if (val < 0.50) return AppColors.cyan;         // Phase 2
    if (val < 0.75) return Colors.purpleAccent;    // Phase 3
    return AppColors.neonGreen;                    // Phase 4
  }

  // ── Phase transitions ─────────────────────────────────────────────────

  void _onReady() {
    setState(() {
      _state = CaptureState.countdown;
      _countdown = 3;
    });
    _countdownTimer = Timer.periodic(const Duration(seconds: 1), (timer) {
      if (_countdown > 1) {
        setState(() => _countdown--);
      } else {
        timer.cancel();
        _startRecording();
      }
    });
  }

  void _startRecording() {
    final provider = Provider.of<GestureProvider>(context, listen: false);

    setState(() {
      _state = CaptureState.recording;
      _countdown = 0;
      _framesCaptured = 0;
      _lastStatus = 'tracking';
    });

    // Tell backend to start collecting frames
    provider.startTraining(widget.gestureName, targetFrames: _targetFrames);
    _trainingStarted = true;

    // Start smooth progress animation
    _progressCtrl.forward();

    // Listen for completion
    _progressCtrl.addStatusListener((status) {
      if (status == AnimationStatus.completed) {
        _finishRecording();
      }
    });
  }

  void _finishRecording() {
    if (_state == CaptureState.complete || _state == CaptureState.processing) {
      return;
    }

    final provider = Provider.of<GestureProvider>(context, listen: false);

    setState(() => _state = CaptureState.processing);

    // Stop training on backend (triggers retrain + save)
    provider.stopTraining();
    _trainingStarted = false;

    // Register the action mapping
    provider.updateMapping(widget.gestureName, widget.action);

    // Brief processing state, then complete
    Future.delayed(const Duration(milliseconds: 600), () {
      if (mounted) {
        setState(() => _state = CaptureState.complete);
        // Auto-advance after showing success
        Future.delayed(const Duration(milliseconds: 800), () {
          if (mounted) widget.onCaptureComplete();
        });
      }
    });
  }

  // ── Smart Pause Logic ──────────────────────────────────────────────────
  void _checkSmartPause(String status) {
    if (_state != CaptureState.recording) return;

    // Only react if status changes or we need to enforce pause
    if (status != _lastStatus) {
      setState(() => _lastStatus = status);
    }

    if (status == 'tracking') {
      if (!_progressCtrl.isAnimating && !_progressCtrl.isCompleted) {
        _progressCtrl.forward();
      }
    } else {
      // hand_lost or moving_too_fast
      if (_progressCtrl.isAnimating) {
        _progressCtrl.stop();
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    return Consumer<GestureProvider>(
      builder: (context, provider, _) {
        // Track real-time frame count from backend
        final resp = provider.currentResponse;
        
        // Update frame count
        if (_state == CaptureState.recording &&
            resp.framesCaptured != null &&
            resp.framesCaptured! > _framesCaptured) {
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (mounted && _state == CaptureState.recording) {
              setState(() => _framesCaptured = resp.framesCaptured!);
            }
          });
        }

        // Run Smart Pause logic
        if (_state == CaptureState.recording) {
          _checkSmartPause(resp.status);
        }

        final isOffline = !provider.isConnected;

        return SizedBox(
          height: 340,
          child: Stack(
            children: [
              // ── Layer 1: Camera Feed + Skeleton ──────────────────────
              Positioned.fill(
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(12),
                  child: Stack(
                    fit: StackFit.expand,
                    children: [
                      const NativeCameraView(),
                      CustomPaint(
                        painter: HandSkeletonPainter(
                          landmarks: resp.landmarks,
                        ),
                      ),
                    ],
                  ),
                ),
              ),

              // ── Layer 2: Instruction Overlay ───────────────────────
              if (_state == CaptureState.instruction)
                Positioned.fill(
                  child: AnimatedOpacity(
                    opacity: _state == CaptureState.instruction ? 1.0 : 0.0,
                    duration: const Duration(milliseconds: 300),
                    child: _buildInstructionOverlay(isOffline),
                  ),
                ),

              // ── Layer 3: HUDs ──────────────────────────────────────
              if (_state == CaptureState.countdown)
                Positioned.fill(child: _buildCountdownHUD()),

              if (_state == CaptureState.recording)
                Positioned.fill(child: _buildRecordingHUD()),

              if (_state == CaptureState.processing)
                Positioned.fill(child: _buildProcessingHUD()),

              if (_state == CaptureState.complete)
                Positioned.fill(child: _buildCompleteHUD()),
            ],
          ),
        );
      },
    );
  }

  // ── Camera Feed & Skeleton ─────────────────────────────────────────────
  // (Implemented inline in build)

  // ── Instruction Overlay ────────────────────────────────────────────────
  Widget _buildInstructionOverlay(bool isOffline) {
    return Container(
      decoration: BoxDecoration(
        color: Colors.black.withOpacity(0.6),
        borderRadius: BorderRadius.circular(12),
      ),
      child: Center(
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              // Animated hand icon
              Container(
                width: 80,
                height: 80,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: AppColors.cyan.withOpacity(0.1),
                  border: Border.all(color: AppColors.cyan.withOpacity(0.3), width: 2),
                ),
                child: const Icon(
                  Icons.pan_tool_alt_rounded,
                  color: AppColors.cyan,
                  size: 36,
                ),
              ),
              const SizedBox(height: 20),
              const Text(
                'Guided Capture',
                style: TextStyle(
                  color: Colors.white,
                  fontSize: 18,
                  fontWeight: FontWeight.w700,
                ),
                textAlign: TextAlign.center,
              ),
              const SizedBox(height: 6),
              Text(
                'Follow the on-screen instructions.\nMove your hand to capture all angles.',
                style: TextStyle(
                  color: AppColors.textSecondary.withOpacity(0.8),
                  fontSize: 13,
                  height: 1.4,
                ),
                textAlign: TextAlign.center,
              ),
              const SizedBox(height: 24),

              if (isOffline) ...[
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                  margin: const EdgeInsets.only(bottom: 12),
                  decoration: BoxDecoration(
                    color: AppColors.magenta.withOpacity(0.15),
                    borderRadius: BorderRadius.circular(6),
                    border: Border.all(color: AppColors.magenta.withOpacity(0.4)),
                  ),
                  child: const Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(Icons.wifi_off_rounded, color: AppColors.magenta, size: 14),
                      SizedBox(width: 6),
                      Text('Backend Offline', style: TextStyle(color: AppColors.magenta, fontSize: 11, fontWeight: FontWeight.w600)),
                    ],
                  ),
                ),
              ],

              ElevatedButton.icon(
                onPressed: isOffline ? null : _onReady,
                icon: const Icon(Icons.play_arrow_rounded, size: 18),
                label: const Text("I'm Ready"),
                style: ElevatedButton.styleFrom(
                  backgroundColor: AppColors.cyan,
                  foregroundColor: AppColors.bg,
                  disabledBackgroundColor: AppColors.textSecondary.withOpacity(0.2),
                  padding: const EdgeInsets.symmetric(horizontal: 28, vertical: 14),
                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
                  elevation: 0,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  // ── Countdown HUD ──────────────────────────────────────────────────────
  Widget _buildCountdownHUD() {
    return Container(
      decoration: BoxDecoration(
        color: Colors.black.withOpacity(0.4),
        borderRadius: BorderRadius.circular(12),
      ),
      child: Center(
        child: TweenAnimationBuilder<double>(
          key: ValueKey(_countdown),
          tween: Tween(begin: 1.2, end: 1.0),
          duration: const Duration(milliseconds: 300),
          curve: Curves.easeOut,
          builder: (context, scale, child) {
            return Transform.scale(
              scale: scale,
              child: Container(
                width: 100,
                height: 100,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: AppColors.cyan.withOpacity(0.15),
                  border: Border.all(color: AppColors.cyan, width: 3),
                  boxShadow: [
                    BoxShadow(color: AppColors.cyan.withOpacity(0.3), blurRadius: 20, spreadRadius: 2),
                  ],
                ),
                child: Center(
                  child: Text(
                    '$_countdown',
                    style: const TextStyle(
                      color: AppColors.cyan,
                      fontSize: 48,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
              ),
            );
          },
        ),
      ),
    );
  }

  // ── Recording HUD ─────────────────────────────────────────────────────
  Widget _buildRecordingHUD() {
    // Determine ring color and alert text based on status
    Color ringColor = _phaseColor;
    String alertText = '';
    
    if (_lastStatus == 'hand_lost') {
      ringColor = AppColors.magenta;
      alertText = 'Hand Lost! Reposition in Center';
    } else if (_lastStatus == 'moving_too_fast') {
      ringColor = Colors.amber;
      alertText = 'Moving too fast! Slow down';
    }

    return Container(
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(12),
      ),
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          // Progress ring with frame count
          AnimatedBuilder(
            animation: _progressCtrl,
            builder: (context, child) {
              return SizedBox(
                width: 140,
                height: 140,
                child: Stack(
                  alignment: Alignment.center,
                  children: [
                    // Background ring glow
                    SizedBox(
                      width: 140,
                      height: 140,
                      child: CircularProgressIndicator(
                        value: _progressCtrl.value,
                        backgroundColor: Colors.white.withOpacity(0.1),
                        valueColor: AlwaysStoppedAnimation<Color>(ringColor),
                        strokeWidth: 8,
                      ),
                    ),
                    // Center content
                    Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        // Recording dot or Alert Icon
                        if (alertText.isNotEmpty)
                          Icon(Icons.warning_amber_rounded, color: ringColor, size: 24)
                        else
                          Container(
                            width: 10,
                            height: 10,
                            decoration: const BoxDecoration(
                              shape: BoxShape.circle,
                              color: AppColors.magenta,
                            ),
                          ),
                        const SizedBox(height: 6),
                        Text(
                          '${(_progressCtrl.value * 100).toInt()}%',
                          style: const TextStyle(
                            color: Colors.white,
                            fontSize: 24,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
              );
            },
          ),
          const SizedBox(height: 16),

          // Frame counter badge
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 5),
            decoration: BoxDecoration(
              color: Colors.black.withOpacity(0.5),
              borderRadius: BorderRadius.circular(20),
              border: Border.all(color: ringColor.withOpacity(0.5)),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Container(
                  width: 6,
                  height: 6,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    color: ringColor,
                  ),
                ),
                const SizedBox(width: 6),
                Text(
                  'Frames: $_framesCaptured / $_targetFrames',
                  style: const TextStyle(
                    color: Colors.white,
                    fontSize: 12,
                    fontWeight: FontWeight.w500,
                    fontFamily: 'monospace',
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 16),

          // Dynamic instruction text / Alert
          AnimatedSwitcher(
            duration: const Duration(milliseconds: 300),
            child: Container(
              key: ValueKey(alertText.isNotEmpty ? alertText : _instructionText),
              padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 8),
              decoration: BoxDecoration(
                color: alertText.isNotEmpty ? ringColor.withOpacity(0.2) : Colors.black.withOpacity(0.6),
                borderRadius: BorderRadius.circular(10),
                border: alertText.isNotEmpty ? Border.all(color: ringColor.withOpacity(0.5)) : null,
              ),
              child: Text(
                alertText.isNotEmpty ? alertText : _instructionText,
                style: TextStyle(
                  color: alertText.isNotEmpty ? ringColor : Colors.white,
                  fontSize: 14,
                  fontWeight: FontWeight.w600,
                ),
                textAlign: TextAlign.center,
              ),
            ),
          ),
        ],
      ),
    );
  }

  // ── Processing HUD ────────────────────────────────────────────────────
  Widget _buildProcessingHUD() {
    return Container(
      decoration: BoxDecoration(
        color: Colors.black.withOpacity(0.75),
        borderRadius: BorderRadius.circular(12),
      ),
      child: Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            SizedBox(
              width: 50,
              height: 50,
              child: CircularProgressIndicator(
                strokeWidth: 3,
                valueColor: AlwaysStoppedAnimation<Color>(AppColors.cyan.withOpacity(0.8)),
              ),
            ),
            const SizedBox(height: 16),
            const Text(
              'Training model...',
              style: TextStyle(color: Colors.white, fontSize: 14, fontWeight: FontWeight.w500),
            ),
          ],
        ),
      ),
    );
  }

  // ── Complete HUD ──────────────────────────────────────────────────────
  Widget _buildCompleteHUD() {
    return Container(
      decoration: BoxDecoration(
        color: Colors.black.withOpacity(0.75),
        borderRadius: BorderRadius.circular(12),
      ),
      child: Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              padding: const EdgeInsets.all(16),
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: AppColors.neonGreen.withOpacity(0.15),
              ),
              child: const Icon(Icons.check_rounded, color: AppColors.neonGreen, size: 40),
            ),
            const SizedBox(height: 12),
            const Text(
              'Capture Complete!',
              style: TextStyle(
                color: AppColors.neonGreen,
                fontSize: 16,
                fontWeight: FontWeight.w700,
              ),
            ),
            const SizedBox(height: 4),
            Text(
              '$_framesCaptured frames collected',
              style: TextStyle(
                color: AppColors.textSecondary.withOpacity(0.8),
                fontSize: 12,
              ),
            ),
          ],
        ),
      ),
    );
  }
}
