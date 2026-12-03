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

class _CenterSquareParams {
        final String sourcePath;
        final String outPath;
        final int targetSize;
        final double cropFactor;

        const _CenterSquareParams({
                required this.sourcePath,
                required this.outPath,
                required this.targetSize,
                required this.cropFactor,
        });
}

/// Recorta o quadrado central 1:1 direto da imagem original sem compressao intermediaria.
Future<String?> _recortarCentroQuadradoEmIsolate(_CenterSquareParams params) async {
        try {
                final bytes = await File(params.sourcePath).readAsBytes();
                final img.Image? decodificada = img.decodeImage(bytes);
                if (decodificada == null) return null;

                final img.Image imagem = img.bakeOrientation(decodificada);
                final int minSide =
                imagem.width < imagem.height ? imagem.width : imagem.height;
                final int squareSide =
                (minSide * params.cropFactor).round().clamp(128, minSide);

                final int cropX = ((imagem.width - squareSide) / 2).round();
                final int cropY = ((imagem.height - squareSide) / 2).round();

                final img.Image quadrada = img.copyCrop(
                        imagem,
                        x: cropX,
                        y: cropY,
                        width: squareSide,
                        height: squareSide,
                );

                final img.Image finalAlta = img.copyResize(
                        quadrada,
                        width: params.targetSize,
                        height: params.targetSize,
                        interpolation: img.Interpolation.cubic,
                );

                final jpgBytes = img.encodeJpg(finalAlta, quality: 97);
                await File(params.outPath).writeAsBytes(jpgBytes, flush: true);
                return params.outPath;
        } catch (e) {
                debugPrint("Erro no isolate de centro quadrado: $e");
                return null;
        }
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

                final jpgBytes = img.encodeJpg(finalAlta, quality: 97);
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
        bool _ocultandoCameraParaAnalise = false;
        bool _flashLigado = false;
        int _selectedCameraIndex = 0;

        double _minZoom = 1.0;
        double _maxZoom = 4.0;
        double _currentZoom = 1.5;

        static const int _targetSize = 2048;
        static const String _kHideCaptureInstructionsKey = 'ocultar_instrucoes_captura';

        @override
        void initState() {
                super.initState();
                _initializeCamera(_selectedCameraIndex);

                WidgetsBinding.instance.addPostFrameCallback((_) {
                        _exibirInstrucoesCapturaSeNecessario(context);
                });
        }

        Future<void> _exibirInstrucoesCapturaSeNecessario(
            BuildContext context, {
                    bool forcarExibicao = false,
            }) async {
                if (!forcarExibicao) {
                        final boxUser = Hive.box('box_usuario');
                        final bool ocultar =
                        (boxUser.get(_kHideCaptureInstructionsKey, defaultValue: false) as bool);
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

                                final double zoomDesejado =
                                (_currentZoom >= 1.5) ? _currentZoom : 1.5;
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

        @override
        void dispose() {
                _controller?.dispose();
                super.dispose();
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

        /// Recorta direto da foto original em isolate (qualidade 97, interpolacao cubic, 2048x2048).
        Future<File> _processarAltaNitidez(String sourcePath) async {
                final String finalOutPath =
                    '${sourcePath}_ds2048_hq_${DateTime.now().millisecondsSinceEpoch}.jpg';

                try {
                        final String? croppedPath = await compute(
                                _recortarCentroQuadradoEmIsolate,
                                _CenterSquareParams(
                                        sourcePath: sourcePath,
                                        outPath: finalOutPath,
                                        targetSize: _targetSize,
                                        cropFactor: 0.90,
                                ),
                        );

                        if (croppedPath != null) {
                                return File(croppedPath);
                        }
                } catch (e) {
                        debugPrint("Erro no recorte alta nitidez: $e");
                }

                return File(sourcePath);
        }

        Future<void> _captureDirectFast() async {
                if (_controller == null ||
                    !_controller!.value.isInitialized ||
                    _isCapturing) {
                        return;
                }

                setState(() {
                        _isCapturing = true;
                        _ocultandoCameraParaAnalise = true;
                });

                try {
                        final XFile picture = await _controller!.takePicture();

                        if (_flashLigado) {
                                try {
                                        await _controller!.setFlashMode(FlashMode.off);
                                        _flashLigado = false;
                                } catch (_) {}
                        }

                        final File imagemFinal = await _processarAltaNitidez(picture.path);

                        if (!await imagemFinal.exists() || await imagemFinal.length() == 0) {
                                if (!mounted) return;
                                setState(() {
                                        _isCapturing = false;
                                        _ocultandoCameraParaAnalise = false;
                                });
                                ScaffoldMessenger.of(context).showSnackBar(
                                        const SnackBar(
                                                content: Text("Falha ao processar a foto capturada."),
                                                backgroundColor: Colors.redAccent,
                                        ),
                                );
                                return;
                        }

                        if (!mounted) return;
                        await _avancarParaAnalise(imagemFinal);
                } catch (e) {
                        debugPrint("Erro ao capturar imagem: $e");
                        if (mounted) {
                                setState(() {
                                        _isCapturing = false;
                                        _ocultandoCameraParaAnalise = false;
                                });
                        }
                }
        }

        Future<void> _pickFromGallery() async {
                if (_isCapturing) return;
                final picker = ImagePicker();
                final pickedFile = await picker.pickImage(source: ImageSource.gallery);

                if (pickedFile != null) {
                        setState(() {
                                _isCapturing = true;
                                _ocultandoCameraParaAnalise = true;
                        });
                        try {
                                final File originalFile = File(pickedFile.path);

                                if (!await originalFile.exists() || await originalFile.length() == 0) {
                                        if (!mounted) return;
                                        setState(() {
                                                _isCapturing = false;
                                                _ocultandoCameraParaAnalise = false;
                                        });
                                        ScaffoldMessenger.of(context).showSnackBar(
                                                const SnackBar(
                                                        content: Text("Falha ao ler a imagem da galeria."),
                                                        backgroundColor: Colors.redAccent,
                                                ),
                                        );
                                        return;
                                }

                                if (!mounted) return;
                                await _avancarParaAnalise(originalFile);
                        } catch (e) {
                                debugPrint("Erro ao selecionar da galeria: $e");
                                if (mounted) {
                                        setState(() {
                                                _isCapturing = false;
                                                _ocultandoCameraParaAnalise = false;
                                        });
                                }
                        }
                }
        }

        Future<File?> _abrirVitaBleachGuide(
            BuildContext context,
            File imagemBase,
            ) async {
                return Navigator.push<File?>(
                        context,
                        PageRouteBuilder(
                                pageBuilder: (ctx, animation, secondaryAnimation) =>
                                    _VitaBleachGuideScreen(
                                            imageFile: imagemBase,
                                            targetSize: _targetSize,
                                    ),
                                transitionsBuilder: (ctx, animation, secondaryAnimation, child) {
                                        return FadeTransition(
                                                opacity: CurvedAnimation(parent: animation, curve: Curves.easeOut),
                                                child: child,
                                        );
                                },
                                transitionDuration: const Duration(milliseconds: 180),
                        ),
                );
        }

        /// Passa pela tela do Vita Bleach Guide para ajuste de pinca na mascara
        /// antes de seguir para /analysis (selecao de BL1, BL2, BL3 e BL4).
        Future<void> _avancarParaAnalise(File imagemBase) async {
                final File? imagemAjustada = await _abrirVitaBleachGuide(context, imagemBase);

                if (imagemAjustada == null || !mounted) {
                        if (mounted) {
                                setState(() {
                                        _isCapturing = false;
                                        _ocultandoCameraParaAnalise = false;
                                });
                        }
                        return;
                }

                final userEmail = _obterEmailUsuarioAtual();

                if (!mounted) return;
                await Navigator.pushNamed(
                        context,
                        '/analysis',
                        arguments: {
                                'image': imagemAjustada.path,
                                'userEmail': userEmail,
                        },
                );

                if (!mounted) return;
                setState(() {
                        _isCapturing = false;
                        _ocultandoCameraParaAnalise = false;
                });

                if (_controller == null || !_controller!.value.isInitialized) {
                        await _initializeCamera(_selectedCameraIndex);
                } else {
                        await _aplicarZoom(_currentZoom);
                }
        }

        String _obterEmailUsuarioAtual() {
                final boxUser = Hive.box('box_usuario');
                return boxUser.get('email', defaultValue: '') as String;
        }

        @override
        Widget build(BuildContext context) {
                if (!_isCameraInitialized || _controller == null) {
                        return const Scaffold(
                                backgroundColor: Colors.black,
                                body: Center(
                                        child: CircularProgressIndicator(color: Colors.white),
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
                                                                        child: Visibility(
                                                                                visible: !_ocultandoCameraParaAnalise,
                                                                                maintainState: true,
                                                                                maintainAnimation: true,
                                                                                child: FittedBox(
                                                                                        fit: BoxFit.cover,
                                                                                        child: SizedBox(
                                                                                                width: _controller!.value.previewSize?.height ?? 1000,
                                                                                                height: _controller!.value.previewSize?.width ?? 1000,
                                                                                                child: CameraPreview(_controller!),
                                                                                        ),
                                                                                ),
                                                                        ),
                                                                ),
                                                        ),
                                                ),
                                        ),
                                        if (_ocultandoCameraParaAnalise)
                                                const Positioned.fill(
                                                        child: ColoredBox(
                                                                color: Colors.black,
                                                                child: Center(
                                                                        child: Column(
                                                                                mainAxisSize: MainAxisSize.min,
                                                                                children: [
                                                                                        CircularProgressIndicator(color: Colors.white),
                                                                                        SizedBox(height: 12),
                                                                                        Text(
                                                                                                'Preparando análise...',
                                                                                                style: TextStyle(
                                                                                                        color: Colors.white70,
                                                                                                        fontSize: 13,
                                                                                                        fontWeight: FontWeight.w600,
                                                                                                ),
                                                                                        ),
                                                                                ],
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
                                                                                                                icon: const Icon(Icons.help_outline,
                                                                                                                    color: Colors.white),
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
                                                                        padding:
                                                                        const EdgeInsets.symmetric(horizontal: 14, vertical: 7),
                                                                        decoration: BoxDecoration(
                                                                                color: Colors.black.withOpacity(0.72),
                                                                                borderRadius: BorderRadius.circular(20),
                                                                        ),
                                                                        child: const Row(
                                                                                mainAxisSize: MainAxisSize.min,
                                                                                children: [
                                                                                        Icon(
                                                                                                Icons.crop_square_rounded,
                                                                                                color: Colors.amberAccent,
                                                                                                size: 17,
                                                                                        ),
                                                                                        SizedBox(width: 7),
                                                                                        Text(
                                                                                                'Preencha o quadro da testa ao queixo',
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

class _VitaBleachGuideScreen extends StatefulWidget {
        final File imageFile;
        final int targetSize;

        const _VitaBleachGuideScreen({
                required this.imageFile,
                required this.targetSize,
        });

        @override
        State<_VitaBleachGuideScreen> createState() => _VitaBleachGuideScreenState();
}

class _VitaBleachGuideScreenState extends State<_VitaBleachGuideScreen> {
        static const String _kHideVitaGuideTipKey = 'ocultar_instrucoes_vita_guide';

        final TransformationController _transformationController =
        TransformationController();
        final GlobalKey _molduraKey = GlobalKey();
        bool _salvando = false;

        @override
        void initState() {
                super.initState();
                WidgetsBinding.instance.addPostFrameCallback((_) {
                        _exibirDicaPincaSeNecessario(forcarExibicao: false);
                });
        }

        @override
        void dispose() {
                _transformationController.dispose();
                super.dispose();
        }

        Future<void> _exibirDicaPincaSeNecessario({
                required bool forcarExibicao,
        }) async {
                final boxUser = Hive.box('box_usuario');
                if (!forcarExibicao) {
                        final bool ocultar =
                        (boxUser.get(_kHideVitaGuideTipKey, defaultValue: false) as bool);
                        if (ocultar || !mounted) return;
                }

                if (!mounted) return;
                bool naoMostrar =
                (boxUser.get(_kHideVitaGuideTipKey, defaultValue: false) as bool);

                await showDialog<void>(
                        context: context,
                        barrierDismissible: true,
                        barrierColor: Colors.black54,
                        builder: (ctx) {
                                return StatefulBuilder(
                                        builder: (dialogCtx, setModalState) {
                                                return AlertDialog(
                                                        shape: RoundedRectangleBorder(
                                                                borderRadius: BorderRadius.circular(16),
                                                        ),
                                                        title: const Row(
                                                                children: [
                                                                        Icon(Icons.pinch_outlined, color: Color(0xFF5C6BC0)),
                                                                        SizedBox(width: 8),
                                                                        Expanded(
                                                                                child: Text(
                                                                                        'Vita Bleach Guide',
                                                                                        style: TextStyle(
                                                                                                fontSize: 17,
                                                                                                fontWeight: FontWeight.bold,
                                                                                        ),
                                                                                ),
                                                                        ),
                                                                ],
                                                        ),
                                                        content: Column(
                                                                mainAxisSize: MainAxisSize.min,
                                                                crossAxisAlignment: CrossAxisAlignment.start,
                                                                children: [
                                                                        const Text(
                                                                                'Use o gesto de pinça e arraste para encaixar o rosto dentro da máscara, '
                                                                                    'focando a região central do rosto sem cobrir olhos, bochechas ou boca '
                                                                                    'e evitando sobras do fundo.',
                                                                                style: TextStyle(fontSize: 13.5, height: 1.4),
                                                                        ),
                                                                        const SizedBox(height: 12),
                                                                        InkWell(
                                                                                onTap: () async {
                                                                                        final novoValor = !naoMostrar;
                                                                                        setModalState(() => naoMostrar = novoValor);
                                                                                        await boxUser.put(_kHideVitaGuideTipKey, novoValor);
                                                                                },
                                                                                child: Row(
                                                                                        children: [
                                                                                                Checkbox(
                                                                                                        value: naoMostrar,
                                                                                                        activeColor: const Color(0xFF5C6BC0),
                                                                                                        visualDensity: VisualDensity.compact,
                                                                                                        onChanged: (val) async {
                                                                                                                final novoValor = val ?? false;
                                                                                                                setModalState(() => naoMostrar = novoValor);
                                                                                                                await boxUser.put(_kHideVitaGuideTipKey, novoValor);
                                                                                                        },
                                                                                                ),
                                                                                                const Expanded(
                                                                                                        child: Text(
                                                                                                                'Não mostrar novamente',
                                                                                                                style: TextStyle(
                                                                                                                        fontSize: 12.5,
                                                                                                                        fontWeight: FontWeight.w600,
                                                                                                                ),
                                                                                                        ),
                                                                                                ),
                                                                                        ],
                                                                                ),
                                                                        ),
                                                                ],
                                                        ),
                                                        actions: [
                                                                TextButton(
                                                                        onPressed: () => Navigator.pop(ctx),
                                                                        child: const Text('Entendi'),
                                                                ),
                                                        ],
                                                );
                                        },
                                );
                        },
                );
        }

        Future<void> _confirmarEnquadramento() async {
                if (_salvando) return;
                setState(() => _salvando = true);

                await Future.delayed(const Duration(milliseconds: 30));
                if (!mounted) return;

                try {
                        final box =
                        _molduraKey.currentContext?.findRenderObject() as RenderBox?;

                        if (box == null || !box.hasSize || box.size.width <= 0) {
                                if (!mounted) return;
                                Navigator.pop(context, widget.imageFile);
                                return;
                        }

                        final outPath =
                            '${widget.imageFile.path}_vita_guia_${DateTime.now().millisecondsSinceEpoch}.jpg';

                        final String? resultadoPath = await compute(
                                _processarMolduraEmIsolate,
                                _CropIsolateParams(
                                        sourcePath: widget.imageFile.path,
                                        outPath: outPath,
                                        boxW: box.size.width,
                                        boxH: box.size.height,
                                        matrixStorage: List<double>.from(_transformationController.value.storage),
                                        targetSize: widget.targetSize,
                                ),
                        );

                        if (!mounted) return;
                        Navigator.pop(
                                context,
                                resultadoPath != null ? File(resultadoPath) : widget.imageFile,
                        );
                } catch (e) {
                        debugPrint("Erro ao recortar no Vita Bleach Guide: $e");
                        if (!mounted) return;
                        Navigator.pop(context, widget.imageFile);
                } finally {
                        if (mounted) setState(() => _salvando = false);
                }
        }

        @override
        Widget build(BuildContext context) {
                return Scaffold(
                        backgroundColor: Colors.black,
                        appBar: AppBar(
                                title: const Text('Vita Bleach Guide'),
                                backgroundColor: const Color(0xFF5C6BC0),
                                foregroundColor: Colors.white,
                                leading: IconButton(
                                        icon: const Icon(Icons.arrow_back),
                                        onPressed: _salvando ? null : () => Navigator.pop(context, null),
                                ),
                                actions: [
                                        IconButton(
                                                tooltip: 'Como ajustar com a pinça',
                                                icon: const Icon(Icons.help_outline),
                                                onPressed: _salvando
                                                    ? null
                                                    : () => _exibirDicaPincaSeNecessario(forcarExibicao: true),
                                        ),
                                        IconButton(
                                                tooltip: 'Resetar enquadramento',
                                                onPressed: _salvando
                                                    ? null
                                                    : () => _transformationController.value = Matrix4.identity(),
                                                icon: const Icon(Icons.refresh),
                                        ),
                                ],
                        ),
                        body: SafeArea(
                                child: Column(
                                        children: [
                                                const Padding(
                                                        padding: EdgeInsets.symmetric(horizontal: 16, vertical: 10),
                                                        child: Text(
                                                                'Ajuste com a pinça para focar o rosto dentro da máscara (BL1, BL2, BL3 e BL4).',
                                                                textAlign: TextAlign.center,
                                                                style: TextStyle(
                                                                        color: Colors.white70,
                                                                        fontSize: 12.5,
                                                                        fontWeight: FontWeight.w500,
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
                                                                                        key: _molduraKey,
                                                                                        decoration: BoxDecoration(
                                                                                                color: const Color(0xFF111827),
                                                                                                borderRadius: BorderRadius.circular(18),
                                                                                                border: Border.all(
                                                                                                        color: Colors.amberAccent,
                                                                                                        width: 2.5,
                                                                                                ),
                                                                                        ),
                                                                                        child: ClipRRect(
                                                                                                borderRadius: BorderRadius.circular(16),
                                                                                                child: Stack(
                                                                                                        fit: StackFit.expand,
                                                                                                        children: [
                                                                                                                InteractiveViewer(
                                                                                                                        transformationController:
                                                                                                                        _transformationController,
                                                                                                                        minScale: 0.7,
                                                                                                                        maxScale: 4.0,
                                                                                                                        boundaryMargin: const EdgeInsets.all(120),
                                                                                                                        child: Image.file(
                                                                                                                                widget.imageFile,
                                                                                                                                fit: BoxFit.contain,
                                                                                                                        ),
                                                                                                                ),
                                                                                                                IgnorePointer(
                                                                                                                        child: CustomPaint(
                                                                                                                                painter: _MascaraRostoPainter(),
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
                                                        padding: const EdgeInsets.fromLTRB(16, 12, 16, 20),
                                                        child: SizedBox(
                                                                width: double.infinity,
                                                                child: ElevatedButton.icon(
                                                                        style: ElevatedButton.styleFrom(
                                                                                backgroundColor: const Color(0xFF5C6BC0),
                                                                                foregroundColor: Colors.white,
                                                                                padding: const EdgeInsets.symmetric(vertical: 14),
                                                                                shape: RoundedRectangleBorder(
                                                                                        borderRadius: BorderRadius.circular(12),
                                                                                ),
                                                                        ),
                                                                        onPressed: _salvando ? null : _confirmarEnquadramento,
                                                                        icon: _salvando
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
                                                                                _salvando ? 'Aplicando...' : 'Seguir para a simulação',
                                                                                style: const TextStyle(fontWeight: FontWeight.bold),
                                                                        ),
                                                                ),
                                                        ),
                                                ),
                                        ],
                                ),
                        ),
                );
        }
}

class _MascaraRostoPainter extends CustomPainter {
        @override
        void paint(Canvas canvas, Size size) {
                final double insetX = size.width * 0.10;
                final double insetY = size.height * 0.14;
                final Rect maskRect = Rect.fromLTRB(
                        insetX,
                        insetY,
                        size.width - insetX,
                        size.height - insetY,
                );

                final RRect maskRRect = RRect.fromRectAndRadius(
                        maskRect,
                        const Radius.circular(24),
                );

                final Path outer = Path()..addRect(Offset.zero & size);
                final Path hole = Path()..addRRect(maskRRect);
                final Path dimPath = Path.combine(PathOperation.difference, outer, hole);

                final Paint dimPaint = Paint()
                        ..color = Colors.black.withOpacity(0.38);
                canvas.drawPath(dimPath, dimPaint);

                final Paint borderPaint = Paint()
                        ..color = Colors.white.withOpacity(0.85)
                        ..style = PaintingStyle.stroke
                        ..strokeWidth = 2.0;
                canvas.drawRRect(maskRRect, borderPaint);
        }

        @override
        bool shouldRepaint(covariant CustomPainter oldDelegate) => false;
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
                        content: Column(
                                mainAxisSize: MainAxisSize.min,
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                        const _ItemDicaCompacta(
                                                icone: Icons.straighten,
                                                texto:
                                                'Distância de 40 a 60 cm para pegar o rosto inteiro (perto demais gera erro na simulação)',
                                        ),
                                        const SizedBox(height: 9),
                                        const _ItemDicaCompacta(
                                                icone: Icons.sentiment_satisfied_alt,
                                                texto:
                                                'Sorriso mostrando bem os dentes, com os dentes superiores e inferiores levemente encostados/alinhados (evite lábios fechados ou cobrindo os dentes)',
                                        ),
                                        const SizedBox(height: 9),
                                        const _ItemDicaCompacta(
                                                icone: Icons.person_outline,
                                                texto:
                                                'Apenas o paciente na foto, com boa iluminação e sem cortes no rosto',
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

        const _ItemDicaCompacta({required this.icone, required this.texto});

        @override
        Widget build(BuildContext context) {
                return Row(
                        children: [
                                Icon(icone, size: 18, color: const Color(0xFF5C6BC0)),
                                const SizedBox(width: 8),
                                Expanded(
                                        child: Text(
                                                texto,
                                                style: const TextStyle(
                                                        fontSize: 12.5,
                                                        fontWeight: FontWeight.w600,
                                                        color: Colors.black87,
                                                ),
                                        ),
                                ),
                        ],
                );
        }
}