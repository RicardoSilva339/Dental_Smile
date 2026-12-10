import 'dart:async';
import 'package:flutter/material.dart';
import 'package:hive_flutter/hive_flutter.dart';
import 'package:dental_smile/api_service.dart';
import 'plans_screen.dart';

class HomeScreen extends StatefulWidget {
  const HomeScreen({super.key});

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen>
    with SingleTickerProviderStateMixin {
  // Flag estática: evita verificações pesadas repetidas na mesma sessão
  static bool _jaInicializouSessao = false;

  int _creditos = 0;
  bool _isLoadingCredits = false;
  Timer? _timerAvisoServidor;
  DateTime? _momentoExibicaoCard;

  // Controlador da animação piscante em vermelho para o aviso de conexão
  late AnimationController _blinkController;
  late Animation<double> _blinkAnimation;

  @override
  void initState() {
    super.initState();

    _blinkController = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 700),
    )..repeat(reverse: true);
    _blinkAnimation =
        Tween<double>(begin: 0.35, end: 1.0).animate(_blinkController);

    // Recupera imediatamente o último saldo salvo em cache local para evitar piscar zero
    final boxUser = Hive.box('box_usuario');
    _creditos = boxUser.get('cached_creditos', defaultValue: 0) as int;

    if (!_jaInicializouSessao) {
      _jaInicializouSessao = true;
      _inicializarECarregarCreditos(isInitial: true);
    } else {
      _inicializarECarregarCreditos(isInitial: false);
    }
  }

  @override
  void dispose() {
    _timerAvisoServidor?.cancel();
    _blinkController.dispose();
    super.dispose();
  }

  // Retorna a chave do utilizador logado no Hive (e-mail) ou string vazia se deslogado
  String _obterApiKeyAtual() {
    final boxUser = Hive.box('box_usuario');
    return boxUser.get('email', defaultValue: '') as String;
  }

  // Guia Rápido integrado (sem depender de imports externos)
  void _exibirGuiaRapido() {
    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
        title: const Row(
          children: [
            Icon(Icons.auto_awesome, color: Color(0xFF5C6BC0), size: 26),
            SizedBox(width: 10),
            Expanded(
              child: Text(
                'Guia Rápido - Dental Smile',
                style: TextStyle(fontWeight: FontWeight.bold, fontSize: 18),
              ),
            ),
          ],
        ),
        content: const SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                '1. Fotografe ou escolha uma foto',
                style: TextStyle(fontWeight: FontWeight.bold, fontSize: 14),
              ),
              SizedBox(height: 2),
              Text(
                'Enquadre o rosto do paciente com boa iluminação e sorriso nítido.',
                style: TextStyle(fontSize: 13, color: Colors.black54),
              ),
              SizedBox(height: 12),
              Text(
                '2. Escolha a tonalidade (BL1 a BL4)',
                style: TextStyle(fontWeight: FontWeight.bold, fontSize: 14),
              ),
              SizedBox(height: 2),
              Text(
                'Selecione a cor desejada na escala VITA Bleachedguide e gere a simulação com IA.',
                style: TextStyle(fontSize: 13, color: Colors.black54),
              ),
              SizedBox(height: 12),
              Text(
                '3. Compare e gere o PDF clínico',
                style: TextStyle(fontWeight: FontWeight.bold, fontSize: 14),
              ),
              SizedBox(height: 2),
              Text(
                'Use o modo deslizante ou cima/baixo com zoom, adicione observações e compartilhe o relatório.',
                style: TextStyle(fontSize: 13, color: Colors.black54),
              ),
            ],
          ),
        ),
        actions: [
          ElevatedButton(
            style: ElevatedButton.styleFrom(
              backgroundColor: const Color(0xFF5C6BC0),
              foregroundColor: Colors.white,
              shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(10)),
            ),
            onPressed: () => Navigator.pop(ctx),
            child: const Text('Entendi',
                style: TextStyle(fontWeight: FontWeight.bold)),
          ),
        ],
      ),
    );
  }

  // Inicializa e consulta os créditos na nuvem com tolerância de 3 segundos
  Future<void> _inicializarECarregarCreditos({bool isInitial = false}) async {
    final apiKey = _obterApiKeyAtual();
    final boxUser = Hive.box('box_usuario');

    if (isInitial && apiKey.isNotEmpty) {
      _timerAvisoServidor?.cancel();
      _timerAvisoServidor = Timer(const Duration(milliseconds: 3000), () {
        if (mounted) {
          _momentoExibicaoCard = DateTime.now();
          setState(() => _isLoadingCredits = true);
        }
      });
    }

    if (apiKey.isEmpty) {
      await ApiService.checkOrRegisterDevice();
      _timerAvisoServidor?.cancel();

      if (mounted) {
        setState(() {
          _creditos = 0;
          _isLoadingCredits = false;
        });

        final bool jaExibiuPopup =
        boxUser.get('ja_exibiu_popup', defaultValue: false) as bool;
        if (!jaExibiuPopup && isInitial) {
          boxUser.put('ja_exibiu_popup', true);
          WidgetsBinding.instance.addPostFrameCallback((_) {
            _exibirPopupBoasVindas();
          });
        }
      }
    } else {
      final resultado = await ApiService.checkCredits(apiKey);
      _timerAvisoServidor?.cancel();

      if (_isLoadingCredits && _momentoExibicaoCard != null) {
        final tempoVisivel =
            DateTime.now().difference(_momentoExibicaoCard!).inMilliseconds;
        if (tempoVisivel < 1500) {
          await Future.delayed(Duration(milliseconds: 1500 - tempoVisivel));
        }
      }

      if (mounted) {
        setState(() {
          if (resultado['success'] == true) {
            _creditos = resultado['creditos'] ?? 0;
            boxUser.put('cached_creditos', _creditos);
          } else {
            _creditos =
            boxUser.get('cached_creditos', defaultValue: _creditos) as int;
          }
          _isLoadingCredits = false;
          _momentoExibicaoCard = null;
        });
      }
    }
  }

  // Modal de Boas-Vindas convidando a ativar 1 simulação gratuita via cadastro
  void _exibirPopupBoasVindas() {
    showDialog(
      context: context,
      barrierDismissible: false,
      builder: (context) => AlertDialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
        title: const Row(
          children: [
            Icon(Icons.card_giftcard, color: Color(0xFF5C6BC0), size: 28),
            SizedBox(width: 10),
            Expanded(
              child: Text(
                'Boas-vindas ao Dental Smile!',
                style: TextStyle(fontWeight: FontWeight.bold, fontSize: 18),
              ),
            ),
          ],
        ),
        content: const Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              'Ganhe 1 Simulação Gratuita para testar o aplicativo agora mesmo em sua clínica!',
              style: TextStyle(
                  fontSize: 14,
                  fontWeight: FontWeight.w600,
                  color: Colors.black87),
            ),
            SizedBox(height: 12),
            Text(
              '1. Crie sua conta rápida de dentista.\n2. Confirme o código de 6 dígitos enviado ao seu e-mail.\n3. Faça sua 1 simulação gratuitamente!',
              style:
              TextStyle(fontSize: 13, color: Colors.black54, height: 1.4),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Depois', style: TextStyle(color: Colors.grey)),
          ),
          ElevatedButton(
            style: ElevatedButton.styleFrom(
              backgroundColor: const Color(0xFF5C6BC0),
              foregroundColor: Colors.white,
              shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(10)),
              padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 10),
            ),
            onPressed: () async {
              Navigator.pop(context);
              await Navigator.push(
                context,
                MaterialPageRoute(
                  builder: (context) =>
                  const PlansScreen(abrirCadastroDireto: true),
                ),
              );
              _inicializarECarregarCreditos();
            },
            child: const Text('Criar Conta Grátis',
                style: TextStyle(fontWeight: FontWeight.bold)),
          ),
        ],
      ),
    );
  }

  // Menu de Escolha Inteligente: Separa Login, Cadastro e Loja
  void _mostrarMenuAcessoOuLoja() {
    final bool estaLogado = _obterApiKeyAtual().isNotEmpty;

    if (estaLogado) {
      Navigator.push(
        context,
        MaterialPageRoute(builder: (context) => const PlansScreen()),
      ).then((_) => _inicializarECarregarCreditos());
      return;
    }

    showModalBottomSheet(
      context: context,
      backgroundColor: Colors.white,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (context) => Padding(
        padding: const EdgeInsets.all(24.0),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            const Text(
              'Acesso do Dentista / Cadastro',
              style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold),
              textAlign: TextAlign.center,
            ),
            const SizedBox(height: 8),
            const Text(
              'Cadastre-se e confirme seu e-mail para liberar 1 simulação gratuita!',
              style: TextStyle(fontSize: 13, color: Colors.black54),
              textAlign: TextAlign.center,
            ),
            const SizedBox(height: 20),

            // Opção 1: Criar Nova Conta
            ElevatedButton.icon(
              style: ElevatedButton.styleFrom(
                backgroundColor: Colors.teal.shade600,
                foregroundColor: Colors.white,
                padding: const EdgeInsets.symmetric(vertical: 14),
                shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(12)),
              ),
              icon: const Icon(Icons.person_add_alt_1),
              label: const Text(
                'Criar Conta (Liberar 1 Simulação)',
                style: TextStyle(fontWeight: FontWeight.bold, fontSize: 15),
              ),
              onPressed: () async {
                Navigator.pop(context);
                await Navigator.push(
                  context,
                  MaterialPageRoute(
                    builder: (context) =>
                    const PlansScreen(abrirCadastroDireto: true),
                  ),
                );
                _inicializarECarregarCreditos();
              },
            ),
            const SizedBox(height: 12),

            // Opção 2: Fazer Login (também dá acesso a Esqueci minha senha)
            ElevatedButton.icon(
              style: ElevatedButton.styleFrom(
                backgroundColor: const Color(0xFF5C6BC0),
                foregroundColor: Colors.white,
                padding: const EdgeInsets.symmetric(vertical: 14),
                shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(12)),
              ),
              icon: const Icon(Icons.login),
              label: const Text(
                'Já tenho conta / Fazer Login',
                style: TextStyle(fontWeight: FontWeight.bold, fontSize: 15),
              ),
              onPressed: () async {
                Navigator.pop(context);
                await Navigator.push(
                  context,
                  MaterialPageRoute(
                    builder: (context) =>
                    const PlansScreen(abrirLoginDireto: true),
                  ),
                );
                _inicializarECarregarCreditos();
              },
            ),
            const SizedBox(height: 12),

            // Opção 3: Ver Pacotes
            OutlinedButton.icon(
              style: OutlinedButton.styleFrom(
                foregroundColor: const Color(0xFF5C6BC0),
                side: const BorderSide(color: Color(0xFF5C6BC0), width: 1.5),
                padding: const EdgeInsets.symmetric(vertical: 12),
                shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(12)),
              ),
              icon: const Icon(Icons.shopping_cart_outlined),
              label: const Text(
                'Ver Pacotes de Créditos',
                style: TextStyle(fontWeight: FontWeight.bold, fontSize: 14),
              ),
              onPressed: () async {
                Navigator.pop(context);
                await Navigator.push(
                  context,
                  MaterialPageRoute(builder: (context) => const PlansScreen()),
                );
                _inicializarECarregarCreditos();
              },
            ),
          ],
        ),
      ),
    );
  }

  // Modal inteligente: diferencia visitante sem cadastro de dentista logado com saldo zerado
  void _mostrarAlertaCreditosEsgotados() {
    final bool estaLogado = _obterApiKeyAtual().isNotEmpty;

    showDialog(
      context: context,
      builder: (context) => AlertDialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
        title: Row(
          children: [
            Icon(
              estaLogado
                  ? Icons.warning_amber_rounded
                  : Icons.lock_person_outlined,
              color: estaLogado ? Colors.redAccent : const Color(0xFF5C6BC0),
              size: 28,
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                estaLogado ? 'Créditos Esgotados' : 'Libere sua 1 Simulação',
                style:
                const TextStyle(fontWeight: FontWeight.bold, fontSize: 18),
                overflow: TextOverflow.ellipsis,
              ),
            ),
          ],
        ),
        content: Text(
          estaLogado
              ? 'Você utilizou todas as suas simulações. Adquira um novo pacote na loja para continuar!'
              : 'Sua 1 simulação gratuita está reservada! Para desbloqueá-la, crie sua conta e confirme o código de 6 dígitos enviado para o seu e-mail.',
          style: const TextStyle(fontSize: 14, height: 1.4),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Cancelar', style: TextStyle(color: Colors.grey)),
          ),
          ElevatedButton.icon(
            style: ElevatedButton.styleFrom(
              backgroundColor: const Color(0xFF5C6BC0),
              foregroundColor: Colors.white,
              shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(10)),
            ),
            onPressed: () async {
              Navigator.pop(context);
              if (!estaLogado) {
                await Navigator.push(
                  context,
                  MaterialPageRoute(
                    builder: (context) =>
                    const PlansScreen(abrirCadastroDireto: true),
                  ),
                );
                _inicializarECarregarCreditos();
              } else {
                _mostrarMenuAcessoOuLoja();
              }
            },
            icon: Icon(
                estaLogado ? Icons.shopping_cart : Icons.person_add_alt_1,
                size: 18),
            label: Text(
              estaLogado ? 'Adquirir Créditos' : 'Criar Conta Grátis',
              style: const TextStyle(fontWeight: FontWeight.bold),
            ),
          ),
        ],
      ),
    );
  }

  void _mostrarAvisoUltimoCredito() {
    ScaffoldMessenger.of(context).hideCurrentSnackBar();
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: const Row(
          children: [
            Icon(Icons.info_outline, color: Colors.amber, size: 20),
            SizedBox(width: 10),
            Expanded(
              child: Text(
                'Atenção: Esta é a sua última simulação disponível!',
                style: TextStyle(fontWeight: FontWeight.bold, fontSize: 13),
              ),
            ),
          ],
        ),
        backgroundColor: Colors.red.shade800,
        duration: const Duration(seconds: 3),
        behavior: SnackBarBehavior.floating,
        margin: const EdgeInsets.all(12),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
      ),
    );
  }

  void _aoClicarNovaSimulacao() {
    final bool estaLogado = _obterApiKeyAtual().isNotEmpty;

    if (!estaLogado || _creditos <= 0) {
      _mostrarAlertaCreditosEsgotados();
      return;
    }

    if (_creditos == 1) {
      _mostrarAvisoUltimoCredito();
    }

    Navigator.pushNamed(context, '/capture')
        .then((_) => _inicializarECarregarCreditos());
  }

  @override
  Widget build(BuildContext context) {
    final apiKeyAtual = _obterApiKeyAtual();
    final bool estaLogado = apiKeyAtual.isNotEmpty;
    final bool saldoZerado = _creditos <= 0;

    return Scaffold(
      backgroundColor: Colors.white,
      body: Stack(
        children: [
          SafeArea(
            child: Column(
              children: [
                // Topo com Marca, Guia Rápido e Badge de Créditos / Conta
                Padding(
                  padding: const EdgeInsets.symmetric(
                      horizontal: 20.0, vertical: 14.0),
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          const Text(
                            'Dental Smile',
                            style: TextStyle(
                              fontSize: 21,
                              fontWeight: FontWeight.bold,
                              color: Color(0xFF3949AB),
                            ),
                          ),
                          const SizedBox(width: 8),
                          InkWell(
                            borderRadius: BorderRadius.circular(16),
                            onTap: _exibirGuiaRapido,
                            child: Container(
                              padding: const EdgeInsets.symmetric(
                                  horizontal: 9, vertical: 4),
                              decoration: BoxDecoration(
                                color: const Color(0xFF5C6BC0).withOpacity(0.1),
                                borderRadius: BorderRadius.circular(16),
                                border: Border.all(
                                    color: const Color(0xFF5C6BC0)
                                        .withOpacity(0.35)),
                              ),
                              child: const Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Icon(Icons.help_outline,
                                      color: Color(0xFF3949AB), size: 14),
                                  SizedBox(width: 4),
                                  Text(
                                    'Guia',
                                    style: TextStyle(
                                      color: Color(0xFF3949AB),
                                      fontSize: 11,
                                      fontWeight: FontWeight.bold,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ),
                        ],
                      ),
                      Container(
                        decoration: BoxDecoration(
                          color: !estaLogado
                              ? const Color(0xFFF3F4F6)
                              : (saldoZerado
                              ? Colors.red.shade50
                              : const Color(0xFF5C6BC0).withOpacity(0.1)),
                          borderRadius: BorderRadius.circular(20),
                          border: Border.all(
                            color: !estaLogado
                                ? Colors.grey.shade300
                                : (saldoZerado
                                ? Colors.red.shade300
                                : const Color(0xFF5C6BC0)
                                .withOpacity(0.4)),
                            width: 1.2,
                          ),
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            InkWell(
                              borderRadius: const BorderRadius.horizontal(
                                  left: Radius.circular(20)),
                              onTap: _mostrarMenuAcessoOuLoja,
                              child: Padding(
                                padding: const EdgeInsets.symmetric(
                                    horizontal: 10, vertical: 6),
                                child: Row(
                                  children: [
                                    Icon(
                                      !estaLogado
                                          ? Icons.lock_outline
                                          : (saldoZerado
                                          ? Icons.add_shopping_cart
                                          : Icons.stars),
                                      color: !estaLogado
                                          ? Colors.black54
                                          : (saldoZerado
                                          ? Colors.red.shade700
                                          : Colors.amber.shade700),
                                      size: 16,
                                    ),
                                    const SizedBox(width: 5),
                                    Text(
                                      !estaLogado ? '1 CR' : '$_creditos CR',
                                      style: TextStyle(
                                        color: !estaLogado
                                            ? Colors.black87
                                            : (saldoZerado
                                            ? Colors.red.shade800
                                            : const Color(0xFF3949AB)),
                                        fontWeight: FontWeight.bold,
                                        fontSize: 13,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                            Container(
                                height: 16,
                                width: 1,
                                color: Colors.grey.shade300),
                            InkWell(
                              borderRadius: const BorderRadius.horizontal(
                                  right: Radius.circular(20)),
                              onTap: _mostrarMenuAcessoOuLoja,
                              child: Padding(
                                padding: const EdgeInsets.symmetric(
                                    horizontal: 10, vertical: 6),
                                child: Row(
                                  children: [
                                    Icon(
                                      estaLogado
                                          ? Icons.account_circle
                                          : Icons.login,
                                      color: const Color(0xFF3949AB),
                                      size: 16,
                                    ),
                                    const SizedBox(width: 4),
                                    Text(
                                      estaLogado ? 'Perfil' : 'Entrar',
                                      style: const TextStyle(
                                        color: Color(0xFF3949AB),
                                        fontWeight: FontWeight.bold,
                                        fontSize: 12,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),

                // Conteúdo Central
                Expanded(
                  child: Center(
                    child: SingleChildScrollView(
                      padding: const EdgeInsets.symmetric(horizontal: 20),
                      child: Column(
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          ElevatedButton.icon(
                            style: ElevatedButton.styleFrom(
                              minimumSize: const Size(double.infinity, 60),
                              textStyle: const TextStyle(
                                  fontSize: 21, fontWeight: FontWeight.w700),
                              shape: RoundedRectangleBorder(
                                borderRadius: BorderRadius.circular(16),
                              ),
                              backgroundColor: const Color(0xFF5C6BC0),
                              foregroundColor: Colors.white,
                              elevation: 2,
                            ),
                            onPressed: _aoClicarNovaSimulacao,
                            icon: const Icon(Icons.camera_alt_outlined,
                                size: 24),
                            label: const Text('Nova Simulação'),
                          ),
                          const SizedBox(height: 16),
                          _buildButton(
                            context,
                            'Histórico de Simulações',
                            '/history',
                            icon: Icons.history,
                          ),
                          const SizedBox(height: 16),
                          _buildButton(
                            context,
                            'Sobre o Tratamento',
                            '/about',
                            icon: Icons.medical_information_outlined,
                          ),
                          const SizedBox(height: 16),
                          OutlinedButton.icon(
                            style: OutlinedButton.styleFrom(
                              minimumSize: const Size(double.infinity, 56),
                              foregroundColor: const Color(0xFF3949AB),
                              side: const BorderSide(
                                  color: Color(0xFF5C6BC0), width: 1.5),
                              textStyle: const TextStyle(
                                  fontSize: 18, fontWeight: FontWeight.w600),
                              shape: RoundedRectangleBorder(
                                borderRadius: BorderRadius.circular(16),
                              ),
                            ),
                            onPressed: _mostrarMenuAcessoOuLoja,
                            icon: const Icon(Icons.person_outline, size: 22),
                            label: Text(
                              estaLogado
                                  ? 'Meu Perfil e Créditos'
                                  : 'Perfil / Entrar ou Cadastrar',
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),

                // Rodapé institucional
                Padding(
                  padding: const EdgeInsets.only(bottom: 14.0, top: 4.0),
                  child: Container(
                    padding:
                    const EdgeInsets.symmetric(horizontal: 14, vertical: 5),
                    decoration: BoxDecoration(
                      color: const Color(0xFFF3F4F6),
                      borderRadius: BorderRadius.circular(16),
                      border: Border.all(color: Colors.grey.shade300),
                    ),
                    child: const Text(
                      'Dental Smile © 2026',
                      style: TextStyle(
                        color: Colors.black54,
                        fontSize: 12,
                        fontWeight: FontWeight.bold,
                        letterSpacing: 0.4,
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
          if (_isLoadingCredits)
            Container(
              color: Colors.black.withOpacity(0.65),
              child: Center(
                child: Container(
                  margin: const EdgeInsets.symmetric(horizontal: 28),
                  padding:
                  const EdgeInsets.symmetric(horizontal: 24, vertical: 28),
                  decoration: BoxDecoration(
                    color: const Color(0xFF2B2B2B).withOpacity(0.95),
                    borderRadius: BorderRadius.circular(18),
                    border: Border.all(
                        color: Colors.redAccent.withOpacity(0.4), width: 1.2),
                  ),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      const CircularProgressIndicator(
                        color: Colors.amber,
                        strokeWidth: 3.5,
                      ),
                      const SizedBox(height: 20),
                      const Text(
                        'Estabelecendo conexão com o servidor,',
                        textAlign: TextAlign.center,
                        style: TextStyle(
                          color: Colors.white,
                          fontSize: 15,
                          fontWeight: FontWeight.bold,
                          height: 1.3,
                        ),
                      ),
                      const SizedBox(height: 6),
                      FadeTransition(
                        opacity: _blinkAnimation,
                        child: const Text(
                          'favor aguardar alguns instantes',
                          textAlign: TextAlign.center,
                          style: TextStyle(
                            color: Colors.redAccent,
                            fontSize: 13,
                            fontWeight: FontWeight.bold,
                            height: 1.3,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }

  Widget _buildButton(BuildContext context, String label, String route,
      {required IconData icon}) {
    return ElevatedButton.icon(
      style: ElevatedButton.styleFrom(
        minimumSize: const Size(double.infinity, 58),
        textStyle: const TextStyle(fontSize: 19, fontWeight: FontWeight.w600),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(16),
        ),
        backgroundColor: Colors.indigo[400],
        foregroundColor: Colors.white,
        elevation: 1.5,
      ),
      onPressed: () => Navigator.pushNamed(context, route),
      icon: Icon(icon, size: 22),
      label: Text(label),
    );
  }
}