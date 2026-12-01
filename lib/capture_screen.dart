import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:camera/camera.dart';
import 'package:image_picker/image_picker.dart';
import 'package:hive_flutter/hive_flutter.dart';
import 'package:image/image.dart' as img;

class _ProcessResult {
        final File file;
        final String? erro;
        _ProcessResult({required this.file, this.erro});
}

class _OvalCropIsolateParams {
        final String sourcePath;
        final String outPath;
        final double previewW;
        final double previewH;
        final double ovalCenterXFrac;
        final double ovalCenterYFrac;
        final double ovalRadiusXFrac;
        final double ovalRadiusYFrac;
        final bool isFrontCamera;
        final int targetSize;

        const _OvalCropIsolateParams({
                required this.sourcePath,
                required this.outPath,
                required this.previewW,
                required this.previewH,
                required this.ovalCenterXFrac,
                required this.ovalCenterYFrac,
                required this.ovalRadiusXFrac,
                required this.ovalRadiusYFrac,
                required this.isFrontCamera,
                required this.targetSize,
        });
}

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

/// Recorta diretamente a regiao da guia oval fixa (testa ao queixo) em isolate.
Future<String?> _processarGuiaOvalEmIsolate(_OvalCropIsolateParams params) async {
        try {
                final bytes = await File(params.sourcePath).readAsBytes();
                final img.Image? decodificada = img.decodeImage(bytes);
                if (decodificada == null) return null;

                img.Image imagem = img.bakeOrientation(decodificada);
                if (params.isFrontCamera) {
                        imagem = img.flipHorizontal(imagem);
                }

                final double imgAspect = imagem.width / imagem.height;
                final double viewAspect = params.previewW / params.previewH;

                double drawW;
                double drawH;
                double offsetX;
                double offsetY;

                if (imgAspect > viewAspect) {
                        drawH = params.previewH;
                        drawW = params.previewH * imgAspect;
                        offsetX = (params.previewW - drawW) / 2.0;
                        offsetY = 0;
                } else {
                        drawW = params.previewW;
                        drawH = params.previewW / imgAspect;
                        offsetX = 0;
                        offsetY = (params.previewH - drawH) / 2.0;
                }

                final double boxHalfW = (params.previewW * params.ovalRadiusXFrac) * 1.12;
                final double boxHalfH = (params.previewH * params.ovalRadiusYFrac) * 1.12;
                final double centerX = params.previewW * params.ovalCenterXFrac;
                final double centerY = params.previewH * params.ovalCenterYFrac;

                final double sideView = (boxHalfW > boxHalfH ? boxHalfW : boxHalfH) * 2.0;
                final double leftView = centerX - (sideView / 2.0);
                final double topView = centerY - (sideView / 2.0);

                final double nx1 = ((leftView - offsetX) / drawW).clamp(0.0, 1.0);
                final double ny1 = ((topView - offsetY) / drawH).clamp(0.0, 1.0);
                final double nx2 = ((leftView + sideView - offsetX) / drawW).clamp(0.0, 1.0);
                final double ny2 = ((topView + sideView - offsetY) / drawH).clamp(0.0, 1.0);

                int cropX = (nx1 * imagem.width).floor().clamp(0, imagem.width - 1);
                int cropY = (ny1 * imagem.height).floor().clamp(0, imagem.height - 1);
                int cropW = ((nx2 - nx1) * imagem.width).round();
                int cropH = ((ny2 - ny1) * imagem.height).round();

                if (cropW < 128) cropW = imagem.width;
                if (cropH < 128) cropH = imagem.height;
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

                final jpgBytes = img.encodeJpg(finalAlta, quality: 96);
                await File(params.outPath).writeAsBytes(jpgBytes, flush: true);
                return params.outPath;
        } catch (e) {
                debugPrint("Erro no isolate da guia oval: $e");
                return null;
        }
}

/// Executa fora da thread principal (isolate) para ajuste manual na galeria.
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

                final jpgBytes = img.encodeJpg(finalAlta, quality: 96);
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
        int _selectedCameraIndex = 0;

        double _minZoom = 1.0;
        double _maxZoom = 4.0;
        double _currentZoom = 1.8;

        final GlobalKey _previewKey = GlobalKey();

        static const int _targetSize = 2048;
        static const String _kHideCaptureInstructionsKey = 'ocultar_instrucoes_captura';

        static const double _ovalCenterXFrac = 0.50;
        static const double _ovalCenterYFrac = 0.48;
        static const double _ovalRadiusXFrac = 0.34;
        static const double _ovalRadiusYFrac = 0.28;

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

                                await _controller!.initialize();
                                if (!mounted) return;

                                _minZoom = await _controller!.getMinZoomLevel();
                                _maxZoom = await _controller!.getMaxZoomLevel();

                                final bool isFront = desc.lensDirection == CameraLensDirection.front;
                                final double zoomDesejado = isFront ? 1.3 : 1.8;
                                final double zoomAplicado = zoomDesejado.clamp(_minZoom, _maxZoom);

                                await _controller!.setZoomLevel(zoomAplicado);

                                if (!mounted) return;
                                setState(() {
                                        _selectedCameraIndex = cameraIndex;
                                        _currentZoom = zoomAplicado;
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

        Future<void> _captureDirectOval() async {
                if (_controller == null ||
                    !_controller!.value.isInitialized ||
                    _isCapturing) {
                        return;
                }

                setState(() {
                        _isCapturing = true;
                        _ocultandoCameraParaAnalise = true;
                });

                bool navegouParaAnalise = false;

                try {
                        final RenderBox? box =
                        _previewKey.currentContext?.findRenderObject() as RenderBox?;
                        final double previewW = (box != null && box.hasSize)
                            ? box.size.width
                            : MediaQuery.of(context).size.width;
                        final double previewH = (box != null && box.hasSize)
                            ? box.size.height
                            : MediaQuery.of(context).size.height;

                        final bool isFront = _cameras != null &&
                            _selectedCameraIndex < _cameras!.length &&
                            _cameras![_selectedCameraIndex].lensDirection ==
                                CameraLensDirection.front;

                        final XFile picture = await _controller!.takePicture();
                        final String outPath =
                            '${picture.path}_oval_${DateTime.now().millisecondsSinceEpoch}.jpg';

                        final String? croppedPath = await compute(
                                _processarGuiaOvalEmIsolate,
                                _OvalCropIsolateParams(
                                        sourcePath: picture.path,
                                        outPath: outPath,
                                        previewW: previewW,
                                        previewH: previewH,
                                        ovalCenterXFrac: _ovalCenterXFrac,
                                        ovalCenterYFrac: _ovalCenterYFrac,
                                        ovalRadiusXFrac: _ovalRadiusXFrac,
                                        ovalRadiusYFrac: _ovalRadiusYFrac,
                                        isFrontCamera: isFront,
                                        targetSize: _targetSize,
                                ),
                        );

                        final File imagemFinal =
                        (croppedPath != null) ? File(croppedPath) : File(picture.path);

                        if (!await imagemFinal.exists() || await imagemFinal.length() == 0) {
                                if (!mounted) return;
                                setState(() {
                                        _isCapturing = false;
                                        _ocultandoCameraParaAnalise = false;
                                });
                                ScaffoldMessenger.of(context).showSnackBar(
                                        const SnackBar(
                                                content: Text("Falha ao processar a foto na guia oval."),
                                                backgroundColor: Colors.redAccent,
                                        ),
                                );
                                return;
                        }

                        if (!mounted) return;
                        navegouParaAnalise = true;
                        await _avancarParaAnalise(imagemFinal);
                } catch (e) {
                        debugPrint("Erro ao capturar imagem: $e");
                } finally {
                        if (mounted && !navegouParaAnalise) {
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
                        setState(() => _isCapturing = true);
                        bool navegouParaAnalise = false;
                        try {
                                final File originalFile = File(pickedFile.path);

                                if (!mounted) return;
                                final File? fotoAjustada =
                                await _abrirAjusteComMoldura(context, originalFile);
                                if (fotoAjustada == null || !mounted) return;

                                setState(() => _ocultandoCameraParaAnalise = true);

                                if (!await fotoAjustada.exists() || await fotoAjustada.length() == 0) {
                                        if (!mounted) return;
                                        setState(() => _ocultandoCameraParaAnalise = false);
                                        ScaffoldMessenger.of(context).showSnackBar(
                                                const SnackBar(
                                                        content: Text("Falha ao ler a imagem ajustada."),
                                                        backgroundColor: Colors.redAccent,
                                                ),
                                        );
                                        return;
                                }

                                if (!mounted) return;
                                navegouParaAnalise = true;
                                await _avancarParaAnalise(fotoAjustada);
                        } finally {
                                if (mounted && !navegouParaAnalise) {
                                        setState(() {
                                                _isCapturing = false;
                                                _ocultandoCameraParaAnalise = false;
                                        });
                                }
                        }
                }
        }

        Future<File?> _abrirAjusteComMoldura(
            BuildContext context,
            File imagemBase,
            ) async {
                return Navigator.push<File?>(
                        context,
                        PageRouteBuilder(
                                pageBuilder: (ctx, animation, secondaryAnimation) =>
                                    _TelaAjusteMolduraCaptura(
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

        Future<void> _avancarParaAnalise(File imagemFinal) async {
                final userEmail = _obterEmailUsuarioAtual();

                if (!mounted) return;
                await Navigator.pushReplacementNamed(
                        context,
                        '/analysis',
                        arguments: {
                                'image': imagemFinal.path,
                                'userEmail': userEmail,
                        },
                );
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

                return Scaffold(
                        backgroundColor: Colors.black,
                        body: Stack(
                                key: _previewKey,
                                children: [
                                        Positioned.fill(
                                                child: Visibility(
                                                        visible: !_ocultandoCameraParaAnalise,
                                                        maintainState: true,
                                                        maintainAnimation: true,
                                                        child: CameraPreview(_controller!),
                                                ),
                                        ),
                                        if (!_ocultandoCameraParaAnalise)
                                                Positioned.fill(
                                                        child: IgnorePointer(
                                                                child: CustomPaint(
                                                                        painter: _GuiaOvalRostoPainter(
                                                                                centerXFrac: _ovalCenterXFrac,
                                                                                centerYFrac: _ovalCenterYFrac,
                                                                                radiusXFrac: _ovalRadiusXFrac,
                                                                                radiusYFrac: _ovalRadiusYFrac,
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
                                                                                        IconButton(
                                                                                                icon: const Icon(Icons.help_outline, color: Colors.white),
                                                                                                tooltip: 'Dicas de Captura',
                                                                                                onPressed: () => _exibirInstrucoesCapturaSeNecessario(
                                                                                                        context,
                                                                                                        forcarExibicao: true,
                                                                                                ),
                                                                                        ),
                                                                                ],
                                                                        ),
                                                                ),
                                                                const SizedBox(height: 8),
                                                                Container(
                                                                        padding:
                                                                        const EdgeInsets.symmetric(horizontal: 14, vertical: 7),
                                                                        decoration: BoxDecoration(
                                                                                color: Colors.black.withOpacity(0.68),
                                                                                borderRadius: BorderRadius.circular(20),
                                                                        ),
                                                                        child: const Row(
                                                                                mainAxisSize: MainAxisSize.min,
                                                                                children: [
                                                                                        Icon(
                                                                                                Icons.face_retouching_natural,
                                                                                                color: Colors.amberAccent,
                                                                                                size: 17,
                                                                                        ),
                                                                                        SizedBox(width: 7),
                                                                                        Text(
                                                                                                'Encaixe da testa ao queixo na oval • 40–60 cm',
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
                                                                                for (final z in [1.0, 1.5, 2.0])
                                                                                        Padding(
                                                                                                padding: const EdgeInsets.symmetric(horizontal: 4),
                                                                                                child: ChoiceChip(
                                                                                                        label: Text(
                                                                                                                '${z.toStringAsFixed(1)}x',
                                                                                                                style: TextStyle(
                                                                                                                        fontSize: 11.5,
                                                                                                                        fontWeight: FontWeight.bold,
                                                                                                                        color: (_currentZoom - z).abs() < 0.15
                                                                                                                            ? Colors.black
                                                                                                                            : Colors.white,
                                                                                                                ),
                                                                                                        ),
                                                                                                        selected: (_currentZoom - z).abs() < 0.15,
                                                                                                        selectedColor: Colors.amberAccent,
                                                                                                        backgroundColor: Colors.black.withOpacity(0.55),
                                                                                                        onSelected: _isCapturing ? null : (_) => _aplicarZoom(z),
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
                                                                        onTap: _captureDirectOval,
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

class _GuiaOvalRostoPainter extends CustomPainter {
        final double centerXFrac;
        final double centerYFrac;
        final double radiusXFrac;
        final double radiusYFrac;

        const _GuiaOvalRostoPainter({
                required this.centerXFrac,
                required this.centerYFrac,
                required this.radiusXFrac,
                required this.radiusYFrac,
        });

        @override
        void paint(Canvas canvas, Size size) {
                final Rect ovalRect = Rect.fromCenter(
                        center: Offset(size.width * centerXFrac, size.height * centerYFrac),
                        width: size.width * radiusXFrac * 2,
                        height: size.height * radiusYFrac * 2,
                );

                final Path telaToda = Path()..addRect(Rect.fromLTWH(0, 0, size.width, size.height));
                final Path ovalPath = Path()..addOval(ovalRect);
                final Path mascaraExterna = Path.combine(PathOperation.difference, telaToda, ovalPath);

                final Paint overlayPaint = Paint()
                        ..color = Colors.black.withOpacity(0.42)
                        ..style = PaintingStyle.fill;
                canvas.drawPath(mascaraExterna, overlayPaint);

                final Paint bordaPaint = Paint()
                        ..color = Colors.amberAccent
                        ..style = PaintingStyle.stroke
                        ..strokeWidth = 2.5;
                canvas.drawOval(ovalRect, bordaPaint);
        }

        @override
        bool shouldRepaint(covariant _GuiaOvalRostoPainter oldDelegate) {
                return oldDelegate.centerXFrac != centerXFrac ||
                    oldDelegate.centerYFrac != centerYFrac ||
                    oldDelegate.radiusXFrac != radiusXFrac ||
                    oldDelegate.radiusYFrac != radiusYFrac;
        }
}

class _TelaAjusteMolduraCaptura extends StatefulWidget {
        final File imageFile;
        final int targetSize;

        const _TelaAjusteMolduraCaptura({
                required this.imageFile,
                required this.targetSize,
        });

        @override
        State<_TelaAjusteMolduraCaptura> createState() =>
            _TelaAjusteMolduraCapturaState();
}

class _TelaAjusteMolduraCapturaState extends State<_TelaAjusteMolduraCaptura> {
        final TransformationController _transformationController =
        TransformationController();
        final GlobalKey _molduraKey = GlobalKey();
        bool _salvando = false;

        @override
        void dispose() {
                _transformationController.dispose();
                super.dispose();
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
                            '${widget.imageFile.path}_moldura_${DateTime.now().millisecondsSinceEpoch}.jpg';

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
                        if (resultadoPath != null) {
                                Navigator.pop(context, File(resultadoPath));
                        } else {
                                Navigator.pop(context, widget.imageFile);
                        }
                } catch (e) {
                        debugPrint("Erro ao recortar moldura: $e");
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
                                title: const Text('Ajustar na Moldura'),
                                backgroundColor: const Color(0xFF5C6BC0),
                                foregroundColor: Colors.white,
                                actions: [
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
                                                                'Arraste ou use pinça com o dedo para posicionar olhos, testa ou sorriso dentro da moldura.',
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
                                                                                                child: InteractiveViewer(
                                                                                                        transformationController: _transformationController,
                                                                                                        minScale: 0.7,
                                                                                                        maxScale: 4.0,
                                                                                                        boundaryMargin: const EdgeInsets.all(120),
                                                                                                        child: Image.file(
                                                                                                                widget.imageFile,
                                                                                                                fit: BoxFit.contain,
                                                                                                        ),
                                                                                                ),
                                                                                        ),
                                                                                ),
                                                                        ),
                                                                ),
                                                        ),
                                                ),
                                                Padding(
                                                        padding: const EdgeInsets.fromLTRB(16, 12, 16, 20),
                                                        child: Row(
                                                                children: [
                                                                        Expanded(
                                                                                child: OutlinedButton(
                                                                                        style: OutlinedButton.styleFrom(
                                                                                                foregroundColor: Colors.white,
                                                                                                side: const BorderSide(color: Colors.white54),
                                                                                                padding: const EdgeInsets.symmetric(vertical: 14),
                                                                                                shape: RoundedRectangleBorder(
                                                                                                        borderRadius: BorderRadius.circular(12),
                                                                                                ),
                                                                                        ),
                                                                                        onPressed:
                                                                                        _salvando ? null : () => Navigator.pop(context, null),
                                                                                        child: const Text('Refazer'),
                                                                                ),
                                                                        ),
                                                                        const SizedBox(width: 14),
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
                                                                                            : const Icon(Icons.check),
                                                                                        label: Text(
                                                                                                _salvando ? 'Aplicando...' : 'Usar Enquadramento',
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