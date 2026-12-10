// Atualizado em: 10/12/2026 (-03)
import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:camera/camera.dart';
import 'package:image_picker/image_picker.dart';
import 'package:hive_flutter/hive_flutter.dart';
import 'package:image/image.dart' as img;

class _CropIsolateParams {
  final String sourcePath;
  final String outPath;
  final double boxW;
  final double boxH;
  final List<double> matrixStorage;
  final int targetSize;

  const _CropIsolateParams({
    required this.sourcePath,
    required this.outPath,
    required this.boxW,
    required this.boxH,
    required this.matrixStorage,
    required this.targetSize,
  });
}

/// Recorta a area ajustada dentro da moldura/mascara em isolate com alta qualidade.
Future<String?> _processarMolduraEmIsolate(_CropIsolateParams params) async {
  try {
    final bytes = await File(params.sourcePath).readAsBytes();
    final img.Image? decodificada = img.decodeImage(bytes);
    if (decodificada == null) return null;

    final img.Image imagem = img.bakeOrientation(decodificada);

    final double imgAspect = imagem.width / imagem.height;
    final double boxAspect = params.boxW / params.boxH;

    double baseW;
    double baseH;
    double baseOffsetX;
    double baseOffsetY;

    if (imgAspect > boxAspect) {
      baseW = params.boxW;
      baseH = params.boxW / imgAspect;
      baseOffsetX = 0;
      baseOffsetY = (params.boxH - baseH) / 2.0;
    } else {
      baseH = params.boxH;
      baseW = params.boxH * imgAspect;
      baseOffsetX = (params.boxW - baseW) / 2.0;
      baseOffsetY = 0;
    }

    final Matrix4 transform = Matrix4.fromList(params.matrixStorage);
    final Matrix4 inv = Matrix4.inverted(transform);

    Offset toImageCoord(Offset framePt) {
      final Offset localPt = MatrixUtils.transformPoint(inv, framePt);
      final double nx = ((localPt.dx - baseOffsetX) / baseW).clamp(0.0, 1.0);
      final double ny = ((localPt.dy - baseOffsetY) / baseH).clamp(0.0, 1.0);
      return Offset(nx * imagem.width, ny * imagem.height);
    }

    final Offset pTopLeft = toImageCoord(Offset.zero);
    final Offset pBottomRight = toImageCoord(Offset(params.boxW, params.boxH));

    int cropX = pTopLeft.dx.floor().clamp(0, imagem.width - 1);
    int cropY = pTopLeft.dy.floor().clamp(0, imagem.height - 1);
    int cropW = (pBottomRight.dx - pTopLeft.dx).round();
    int cropH = (pBottomRight.dy - pTopLeft.dy).round();

    if (cropW < 64) cropW = imagem.width;
    if (cropH < 64) cropH = imagem.height;
    if (cropX + cropW > imagem.width) cropW = imagem.width - cropX;
    if (cropY + cropH > imagem.height) cropH = imagem.height - cropY;

    final img.Image recortada = img.copyCrop(
      imagem,
      x: cropX,
      y: cropY,
      width: cropW,
      height: cropH,
    );

    final img.Image finalAlta = img.copyResize(
      recortada,
      width: params.targetSize,
      height: params.targetSize,
      interpolation: img.Interpolation.cubic,
    );

    final jpgBytes = img.encodeJpg(finalAlta, quality: 92);
    await File(params.outPath).writeAsBytes(jpgBytes, flush: true);
    return params.outPath;
  } catch (e) {
    debugPrint("Erro no isolate de recorte da moldura: $e");
    return null;
  }
}

class CaptureScreen extends StatefulWidget {
  const CaptureScreen({super.key});

  @override
  State<CaptureScreen> createState() => _CaptureScreenState();
}

class _CaptureScreenState extends State<CaptureScreen> {
  CameraController? _controller;
  List<CameraDescription>? _cameras;
  bool _isCameraInitialized = false;
  bool _isCapturing = false;
  bool _isConfirmingCrop = false;
  bool _flashLigado = false;
  int _selectedCameraIndex = 0;

  // Quando preenchido, trava a foto na mesma tela para ajuste de pinça/arraste
  File? _fotoCapturadaParaAjuste;
  final TransformationController _pinchController = TransformationController();
  final GlobalKey _molduraAjusteKey = GlobalKey();

  double _minZoom = 1.0;
  double _maxZoom = 4.0;
  double _currentZoom = 1.5;

  static const int _targetSize = 1424;
  static const String _kHideCaptureInstructionsKey =
      'ocultar_instrucoes_captura';

  @override
  void initState() {
    super.initState();
    _initializeCamera(_selectedCameraIndex);

    WidgetsBinding.instance.addPostFrameCallback((_) {
      _exibirInstrucoesCapturaSeNecessario(context);
    });
  }

  @override
  void dispose() {
    _pinchController.dispose();
    _controller?.dispose();
    super.dispose();
  }

  Future<void> _exibirInstrucoesCapturaSeNecessario(
      BuildContext context, {
        bool forcarExibicao = false,
      }) async {
    if (!forcarExibicao) {
      final boxUser = Hive.box('box_usuario');
      final bool ocultar = (boxUser.get(_kHideCaptureInstructionsKey,
          defaultValue: false) as bool);
      if (ocultar || !mounted) return;
    }

    if (!mounted) return;
    _exibirInstrucoesCaptura(context);
  }

  Future<void> _initializeCamera(int cameraIndex) async {
    try {
      _cameras = await availableCameras();
      if (_cameras != null && _cameras!.isNotEmpty) {
        if (cameraIndex >= _cameras!.length) cameraIndex = 0;

        final desc = _cameras![cameraIndex];
        _controller = CameraController(
          desc,
          ResolutionPreset.max,
          enableAudio: false,
        );

        try {
          await _controller!.initialize();
        } catch (_) {
          await _controller?.dispose();
          _controller = CameraController(
            desc,
            ResolutionPreset.veryHigh,
            enableAudio: false,
          );
          await _controller!.initialize();
        }

        if (!mounted) return;

        try {
          await _controller!.setFlashMode(FlashMode.off);
        } catch (_) {}

        _minZoom = await _controller!.getMinZoomLevel();
        _maxZoom = await _controller!.getMaxZoomLevel();

        final double zoomDesejado = (_currentZoom >= 1.5) ? _currentZoom : 1.5;
        final double zoomAplicado = zoomDesejado.clamp(_minZoom, _maxZoom);

        await _controller!.setZoomLevel(zoomAplicado);

        if (!mounted) return;
        setState(() {
          _selectedCameraIndex = cameraIndex;
          _currentZoom = zoomAplicado;
          _flashLigado = false;
          _isCameraInitialized = true;
        });
      }
    } catch (e) {
      debugPrint("Erro ao inicializar a câmera: $e");
    }
  }

  Future<void> _aplicarZoom(double zoom) async {
    if (_controller == null || !_controller!.value.isInitialized) return;
    final double clamped = zoom.clamp(_minZoom, _maxZoom);
    try {
      await _controller!.setZoomLevel(clamped);
      if (mounted) {
        setState(() => _currentZoom = clamped);
      }
    } catch (e) {
      debugPrint("Erro ao ajustar zoom: $e");
    }
  }

  Future<void> _alternarFlash() async {
    if (_controller == null || !_controller!.value.isInitialized) return;
    final bool novoEstado = !_flashLigado;
    try {
      await _controller!.setFlashMode(
        novoEstado ? FlashMode.torch : FlashMode.off,
      );
      if (mounted) {
        setState(() => _flashLigado = novoEstado);
      }
    } catch (e) {
      debugPrint("Flash não suportado nesta câmera: $e");
    }
  }

  Future<void> _switchCamera() async {
    if (_cameras == null || _cameras!.length < 2) return;
    int novoIndice = (_selectedCameraIndex + 1) % _cameras!.length;
    setState(() => _isCameraInitialized = false);
    await _controller?.dispose();
    await _initializeCamera(novoIndice);
  }

  void _exibirInstrucoesCaptura(BuildContext context) {
    showDialog(
      context: context,
      barrierDismissible: false,
      builder: (ctx) {
        return _ModalInstrucoesLeitura(
          hideKey: _kHideCaptureInstructionsKey,
          onConfirm: () => Navigator.pop(ctx),
        );
      },
    );
  }

  void _prepararAjusteNaMesmaTela(File arquivo) {
    _pinchController.value = Matrix4.identity();
    setState(() {
      _fotoCapturadaParaAjuste = arquivo;
      _isCapturing = false;
      _isConfirmingCrop = false;
    });
  }

  void _voltarParaCamera() {
    _pinchController.value = Matrix4.identity();
    setState(() {
      _fotoCapturadaParaAjuste = null;
      _isCapturing = false;
      _isConfirmingCrop = false;
    });
  }

  Future<void> _captureDirectFast() async {
    if (_controller == null ||
        !_controller!.value.isInitialized ||
        _isCapturing) {
      return;
    }

    setState(() => _isCapturing = true);

    try {
      final XFile picture = await _controller!.takePicture();

      if (_flashLigado) {
        try {
          await _controller!.setFlashMode(FlashMode.off);
          _flashLigado = false;
        } catch (_) {}
      }

      final File fotoOriginal = File(picture.path);

      if (!await fotoOriginal.exists() || await fotoOriginal.length() == 0) {
        if (!mounted) return;
        setState(() => _isCapturing = false);
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text("Falha ao processar a foto capturada."),
            backgroundColor: Colors.redAccent,
          ),
        );
        return;
      }

      if (!mounted) return;
      _prepararAjusteNaMesmaTela(fotoOriginal);
    } catch (e) {
      debugPrint("Erro ao capturar imagem: $e");
      if (mounted) {
        setState(() => _isCapturing = false);
      }
    }
  }

  Future<void> _pickFromGallery() async {
    if (_isCapturing) return;
    final picker = ImagePicker();
    final pickedFile = await picker.pickImage(source: ImageSource.gallery);

    if (pickedFile != null) {
      setState(() => _isCapturing = true);
      try {
        final File originalFile = File(pickedFile.path);

        if (!await originalFile.exists() || await originalFile.length() == 0) {
          if (!mounted) return;
          setState(() => _isCapturing = false);
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(
              content: Text("Falha ao ler a imagem da galeria."),
              backgroundColor: Colors.redAccent,
            ),
          );
          return;
        }

        if (!mounted) return;
        _prepararAjusteNaMesmaTela(originalFile);
      } catch (e) {
        debugPrint("Erro ao selecionar da galeria: $e");
        if (mounted) {
          setState(() => _isCapturing = false);
        }
      }
    }
  }

  /// Recorta o enquadramento ajustado com pinça na mesma tela e segue para /analysis
  /// (onde fica o guia de tons / seleção de BL1, BL2, BL3 e BL4).
  Future<void> _confirmarEAvancarParaAnalise() async {
    final File? baseFile = _fotoCapturadaParaAjuste;
    if (baseFile == null || _isConfirmingCrop) return;

    setState(() => _isConfirmingCrop = true);

    try {
      await Future<void>.delayed(Duration.zero);
      if (!mounted) return;

      File imagemFinal = baseFile;
      final box =
      _molduraAjusteKey.currentContext?.findRenderObject() as RenderBox?;

      if (box != null && box.hasSize && box.size.width > 0) {
        final outPath =
            '${baseFile.path}_ds_ajuste_${DateTime.now().millisecondsSinceEpoch}.jpg';

        final String? resultadoPath = await compute(
          _processarMolduraEmIsolate,
          _CropIsolateParams(
            sourcePath: baseFile.path,
            outPath: outPath,
            boxW: box.size.width,
            boxH: box.size.height,
            matrixStorage: List<double>.from(_pinchController.value.storage),
            targetSize: _targetSize,
          ),
        );

        if (resultadoPath != null) {
          imagemFinal = File(resultadoPath);
        }
      }

      if (!await imagemFinal.exists() || await imagemFinal.length() == 0) {
        if (!mounted) return;
        setState(() => _isConfirmingCrop = false);
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text("Não foi possível preparar a imagem ajustada."),
            backgroundColor: Colors.redAccent,
          ),
        );
        return;
      }

      final userEmail = _obterEmailUsuarioAtual();
      if (!mounted) return;

      await Navigator.pushNamed(
        context,
        '/analysis',
        arguments: {
          'image': imagemFinal.path,
          'userEmail': userEmail,
        },
      );

      if (!mounted) return;
      _voltarParaCamera();
    } catch (e) {
      debugPrint("Erro ao confirmar ajuste de pinça: $e");
      if (mounted) {
        setState(() => _isConfirmingCrop = false);
      }
    }
  }

  String _obterEmailUsuarioAtual() {
    final boxUser = Hive.box('box_usuario');
    return boxUser.get('email', defaultValue: '') as String;
  }

  @override
  Widget build(BuildContext context) {
    // Modo 2 (mesma tela, fundo branco limpo): foto travada para ajuste por pinça + grade
    if (_fotoCapturadaParaAjuste != null) {
      return Scaffold(
        backgroundColor: Colors.white,
        appBar: AppBar(
          title: const Text('Ajustar Enquadramento'),
          backgroundColor: Colors.white,
          foregroundColor: Colors.black87,
          elevation: 0.5,
          leading: IconButton(
            icon: const Icon(Icons.arrow_back),
            onPressed: _isConfirmingCrop ? null : _voltarParaCamera,
          ),
          actions: [
            IconButton(
              tooltip: 'Resetar pinça',
              onPressed: _isConfirmingCrop
                  ? null
                  : () => _pinchController.value = Matrix4.identity(),
              icon: const Icon(Icons.refresh),
            ),
          ],
        ),
        body: SafeArea(
          child: Column(
            children: [
              const Padding(
                padding: EdgeInsets.fromLTRB(16, 12, 16, 8),
                child: Text(
                  'Use a pinça e arraste para centralizar o rosto e o sorriso dentro da grade.',
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    color: Colors.black87,
                    fontSize: 13.5,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              Expanded(
                child: Center(
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 16),
                    child: AspectRatio(
                      aspectRatio: 1 / 1,
                      child: Container(
                        key: _molduraAjusteKey,
                        decoration: BoxDecoration(
                          color: const Color(0xFFF3F4F6),
                          borderRadius: BorderRadius.circular(16),
                          border: Border.all(
                            color: const Color(0xFF5C6BC0),
                            width: 2,
                          ),
                        ),
                        child: ClipRRect(
                          borderRadius: BorderRadius.circular(14),
                          child: Stack(
                            fit: StackFit.expand,
                            children: [
                              InteractiveViewer(
                                transformationController: _pinchController,
                                minScale: 0.8,
                                maxScale: 4.5,
                                boundaryMargin: const EdgeInsets.all(140),
                                child: Image.file(
                                  _fotoCapturadaParaAjuste!,
                                  fit: BoxFit.contain,
                                ),
                              ),
                              const IgnorePointer(
                                child: CustomPaint(
                                  painter: _GradeEnquadramentoPainter(
                                    corLinha: Color(0x99FFFFFF),
                                    espessura: 1.0,
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 10, 16, 20),
                child: Row(
                  children: [
                    Expanded(
                      child: OutlinedButton(
                        style: OutlinedButton.styleFrom(
                          foregroundColor: Colors.black87,
                          side: const BorderSide(color: Colors.black26),
                          padding: const EdgeInsets.symmetric(vertical: 14),
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(12),
                          ),
                        ),
                        onPressed: _isConfirmingCrop ? null : _voltarParaCamera,
                        child: const Text(
                          'Refazer',
                          style: TextStyle(fontWeight: FontWeight.bold),
                        ),
                      ),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      flex: 2,
                      child: ElevatedButton.icon(
                        style: ElevatedButton.styleFrom(
                          backgroundColor: const Color(0xFF5C6BC0),
                          foregroundColor: Colors.white,
                          padding: const EdgeInsets.symmetric(vertical: 14),
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(12),
                          ),
                        ),
                        onPressed:
                        _isConfirmingCrop ? null : _confirmarEAvancarParaAnalise,
                        icon: _isConfirmingCrop
                            ? const SizedBox(
                          width: 18,
                          height: 18,
                          child: CircularProgressIndicator(
                            color: Colors.white,
                            strokeWidth: 2,
                          ),
                        )
                            : const Icon(Icons.arrow_forward),
                        label: Text(
                          _isConfirmingCrop
                              ? 'Preparando...'
                              : 'Escolher Tom (BL1–BL4)',
                          style: const TextStyle(fontWeight: FontWeight.bold),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      );
    }

    if (!_isCameraInitialized || _controller == null) {
      return const Scaffold(
        backgroundColor: Colors.white,
        body: Center(
          child: CircularProgressIndicator(color: Color(0xFF5C6BC0)),
        ),
      );
    }

    final bool isFront = _cameras != null &&
        _selectedCameraIndex < _cameras!.length &&
        _cameras![_selectedCameraIndex].lensDirection ==
            CameraLensDirection.front;

    return Scaffold(
      backgroundColor: Colors.black,
      body: Stack(
        children: [
          Center(
            child: AspectRatio(
              aspectRatio: 1 / 1,
              child: Container(
                decoration: BoxDecoration(
                  border: Border.all(
                    color: Colors.amberAccent.withOpacity(0.85),
                    width: 2,
                  ),
                ),
                child: ClipRect(
                  child: Stack(
                    fit: StackFit.expand,
                    children: [
                      FittedBox(
                        fit: BoxFit.cover,
                        child: SizedBox(
                          width: _controller!.value.previewSize?.height ?? 1000,
                          height: _controller!.value.previewSize?.width ?? 1000,
                          child: CameraPreview(_controller!),
                        ),
                      ),
                      const IgnorePointer(
                        child: CustomPaint(
                          painter: _GradeEnquadramentoPainter(
                            corLinha: Color(0x88FFFFFF),
                            espessura: 1.0,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
          SafeArea(
            child: Column(
              children: [
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 8.0),
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      IconButton(
                        icon: const Icon(Icons.arrow_back, color: Colors.white),
                        onPressed: () => Navigator.pop(context),
                      ),
                      const Text(
                        'Simulação de Sorriso',
                        style: TextStyle(
                          color: Colors.white,
                          fontSize: 18,
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                      Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          if (!isFront)
                            IconButton(
                              icon: Icon(
                                _flashLigado ? Icons.flash_on : Icons.flash_off,
                                color: _flashLigado
                                    ? Colors.amberAccent
                                    : Colors.white70,
                              ),
                              tooltip: _flashLigado
                                  ? 'Desligar Flash'
                                  : 'Ligar Flash',
                              onPressed: _isCapturing ? null : _alternarFlash,
                            ),
                          IconButton(
                            icon: const Icon(
                              Icons.help_outline,
                              color: Colors.white,
                            ),
                            tooltip: 'Dicas de Captura',
                            onPressed: () =>
                                _exibirInstrucoesCapturaSeNecessario(
                                  context,
                                  forcarExibicao: true,
                                ),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 6),
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 14,
                    vertical: 7,
                  ),
                  decoration: BoxDecoration(
                    color: Colors.black.withOpacity(0.72),
                    borderRadius: BorderRadius.circular(20),
                  ),
                  child: const Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(
                        Icons.grid_on_rounded,
                        color: Colors.amberAccent,
                        size: 17,
                      ),
                      SizedBox(width: 7),
                      Text(
                        'Alinhe o rosto e o sorriso na grade!',
                        style: TextStyle(
                          color: Colors.white,
                          fontSize: 12.5,
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 8),
                Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    for (final z in [1.5, 2.0])
                      Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 6),
                        child: ChoiceChip(
                          label: Text(
                            '${z.toStringAsFixed(1)}x',
                            style: TextStyle(
                              fontSize: 12.5,
                              fontWeight: FontWeight.bold,
                              color: (_currentZoom - z).abs() < 0.15
                                  ? Colors.black
                                  : Colors.white,
                            ),
                          ),
                          selected: (_currentZoom - z).abs() < 0.15,
                          selectedColor: Colors.amberAccent,
                          backgroundColor: Colors.black.withOpacity(0.65),
                          onSelected:
                          _isCapturing ? null : (_) => _aplicarZoom(z),
                        ),
                      ),
                  ],
                ),
              ],
            ),
          ),
          Positioned(
            bottom: 40,
            left: 0,
            right: 0,
            child: Row(
              mainAxisAlignment: MainAxisAlignment.spaceEvenly,
              children: [
                FloatingActionButton(
                  heroTag: 'btnGaleria',
                  backgroundColor: Colors.blue[300],
                  onPressed: _isCapturing ? null : _pickFromGallery,
                  child: const Icon(Icons.photo_library, color: Colors.white),
                ),
                _isCapturing
                    ? const CircularProgressIndicator(color: Colors.white)
                    : GestureDetector(
                  onTap: _captureDirectFast,
                  child: Container(
                    height: 75,
                    width: 75,
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      border: Border.all(color: Colors.white, width: 4),
                      color: const Color(0xFF5C6BC0),
                      boxShadow: [
                        BoxShadow(
                          color: Colors.black.withOpacity(0.4),
                          blurRadius: 8,
                          spreadRadius: 2,
                        ),
                      ],
                    ),
                    child: const Icon(
                      Icons.camera_alt,
                      color: Colors.white,
                      size: 34,
                    ),
                  ),
                ),
                FloatingActionButton(
                  heroTag: 'btnSwitchCamera',
                  backgroundColor: Colors.grey[800],
                  onPressed: _isCapturing ? null : _switchCamera,
                  child: const Icon(Icons.switch_camera, color: Colors.white),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _GradeEnquadramentoPainter extends CustomPainter {
  final Color corLinha;
  final double espessura;

  const _GradeEnquadramentoPainter({
    required this.corLinha,
    required this.espessura,
  });

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = corLinha
      ..strokeWidth = espessura;

    final double w = size.width;
    final double h = size.height;

    canvas.drawLine(Offset(w / 3, 0), Offset(w / 3, h), paint);
    canvas.drawLine(Offset(2 * w / 3, 0), Offset(2 * w / 3, h), paint);
    canvas.drawLine(Offset(0, h / 3), Offset(w, h / 3), paint);
    canvas.drawLine(Offset(0, 2 * h / 3), Offset(w, 2 * h / 3), paint);
  }

  @override
  bool shouldRepaint(covariant _GradeEnquadramentoPainter oldDelegate) {
    return oldDelegate.corLinha != corLinha ||
        oldDelegate.espessura != espessura;
  }
}

class _ModalInstrucoesLeitura extends StatefulWidget {
  final String hideKey;
  final VoidCallback onConfirm;

  const _ModalInstrucoesLeitura({
    required this.hideKey,
    required this.onConfirm,
  });

  @override
  State<_ModalInstrucoesLeitura> createState() =>
      _ModalInstrucoesLeituraState();
}

class _ModalInstrucoesLeituraState extends State<_ModalInstrucoesLeitura>
    with SingleTickerProviderStateMixin {
  late final AnimationController _blinkController;
  late final Animation<double> _blinkOpacity;
  bool _naoMostrarNovamente = false;

  @override
  void initState() {
    super.initState();
    final boxUser = Hive.box('box_usuario');
    _naoMostrarNovamente =
    (boxUser.get(widget.hideKey, defaultValue: false) as bool);

    _blinkController = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 600),
    )..repeat(reverse: true);

    _blinkOpacity = Tween<double>(begin: 0.2, end: 1.0).animate(
      CurvedAnimation(parent: _blinkController, curve: Curves.easeInOut),
    );
  }

  @override
  void dispose() {
    _blinkController.dispose();
    super.dispose();
  }

  Future<void> _alternarNaoMostrar(bool valor) async {
    setState(() => _naoMostrarNovamente = valor);
    final boxUser = Hive.box('box_usuario');
    await boxUser.put(widget.hideKey, valor);
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(18)),
      insetPadding: const EdgeInsets.symmetric(horizontal: 26, vertical: 24),
      titlePadding: const EdgeInsets.fromLTRB(20, 16, 20, 6),
      contentPadding: const EdgeInsets.fromLTRB(20, 4, 20, 8),
      actionsPadding: const EdgeInsets.fromLTRB(16, 0, 16, 14),
      title: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          FadeTransition(
            opacity: _blinkOpacity,
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
              decoration: BoxDecoration(
                color: Colors.red.withOpacity(0.12),
                borderRadius: BorderRadius.circular(8),
                border: Border.all(color: Colors.red, width: 1.2),
              ),
              child: const Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(
                    Icons.priority_high_rounded,
                    color: Colors.red,
                    size: 20,
                  ),
                  SizedBox(width: 4),
                  Text(
                    'LEIA COM ATENÇÃO!',
                    style: TextStyle(
                      color: Colors.red,
                      fontWeight: FontWeight.w900,
                      fontSize: 14,
                      letterSpacing: 0.6,
                    ),
                  ),
                ],
              ),
            ),
          ),
          const SizedBox(height: 8),
          const Row(
            children: [
              Icon(
                Icons.camera_enhance_rounded,
                color: Color(0xFF5C6BC0),
                size: 22,
              ),
              SizedBox(width: 8),
              Expanded(
                child: Text(
                  'Padrão Ideal da Foto',
                  style: TextStyle(
                    fontWeight: FontWeight.bold,
                    fontSize: 17,
                  ),
                ),
              ),
            ],
          ),
        ],
      ),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const _ItemDicaCompacta(
              icone: Icons.straighten,
              texto:
              'Distância de 40 a 60 cm para pegar o rosto inteiro (minimizando sobra de objetos ao fundo).',
            ),
            const SizedBox(height: 9),
            const _ItemDicaCompacta(
              icone: Icons.sentiment_satisfied_alt,
              texto:
              'Mantenha os dentes ligeiramente entreabertos (sem encostar superior com inferior) e com boa luz frontal.',
            ),
            const SizedBox(height: 9),
            const _ItemDicaCompacta(
              icone: Icons.verified_user_outlined,
              destaque: true,
              texto:
              'Melhor opção: para maior nitidez e detalhes, fotografe com a câmera traseira do celular em 2x e selecione a foto na opção galeria do App.',
            ),
            const SizedBox(height: 10),
            InkWell(
              onTap: () => _alternarNaoMostrar(!_naoMostrarNovamente),
              child: Row(
                children: [
                  Checkbox(
                    value: _naoMostrarNovamente,
                    activeColor: const Color(0xFF5C6BC0),
                    visualDensity: VisualDensity.compact,
                    onChanged: (val) => _alternarNaoMostrar(val ?? false),
                  ),
                  const Expanded(
                    child: Text(
                      'Não mostrar novamente',
                      style: TextStyle(
                        fontSize: 12.5,
                        fontWeight: FontWeight.w600,
                        color: Colors.black87,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
      actions: [
        SizedBox(
          width: double.infinity,
          child: ElevatedButton(
            style: ElevatedButton.styleFrom(
              backgroundColor: const Color(0xFF5C6BC0),
              foregroundColor: Colors.white,
              padding: const EdgeInsets.symmetric(vertical: 11),
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(10),
              ),
            ),
            onPressed: widget.onConfirm,
            child: const Text(
              'Entendido',
              style: TextStyle(fontWeight: FontWeight.bold, fontSize: 14),
            ),
          ),
        ),
      ],
    );
  }
}

class _ItemDicaCompacta extends StatelessWidget {
  final IconData icone;
  final String texto;
  final bool destaque;

  const _ItemDicaCompacta({
    required this.icone,
    required this.texto,
    this.destaque = false,
  });

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: destaque
          ? const EdgeInsets.symmetric(horizontal: 8, vertical: 6)
          : EdgeInsets.zero,
      decoration: destaque
          ? BoxDecoration(
        color: const Color(0xFF5C6BC0).withOpacity(0.08),
        borderRadius: BorderRadius.circular(8),
        border: Border.all(
          color: const Color(0xFF5C6BC0).withOpacity(0.35),
        ),
      )
          : null,
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.only(top: 1),
            child: Icon(
              icone,
              size: 18,
              color:
              destaque ? const Color(0xFF3F51B5) : const Color(0xFF5C6BC0),
            ),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              texto,
              style: TextStyle(
                fontSize: 12.5,
                fontWeight: destaque ? FontWeight.w700 : FontWeight.w600,
                color: Colors.black87,
                height: 1.32,
              ),
            ),
          ),
        ],
      ),
    );
  }
}