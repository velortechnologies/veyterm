"""Exercise the real veyterm binary against a disposable pinned-TLS Gateway double."""
import base64, hashlib, json, os, pathlib, pty, select, socket, ssl, struct, subprocess, tempfile, threading, time, fcntl, termios
with tempfile.TemporaryDirectory(prefix='veyterm-wss-fault-') as tmp:
    cert=tmp+'/cert.pem'; private=tmp+'/key.pem'
    config=tmp+'/openssl.cnf'
    pathlib.Path(config).write_text('[req]\ndistinguished_name=dn\nx509_extensions=v3\n[dn]\n[v3]\nbasicConstraints=critical,CA:FALSE\nsubjectAltName=DNS:localhost,IP:127.0.0.1\n')
    subprocess.run(['openssl','req' ,'-x509','-newkey','rsa:2048','-sha256','-nodes','-keyout',private,'-out',cert,'-days','1','-subj','/CN=localhost','-config',config],check=True,stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL)
    der=ssl.PEM_cert_to_DER_cert(pathlib.Path(cert).read_text()); pin=hashlib.sha256(der).hexdigest()
    context=ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER);context.load_cert_chain(cert,private)
    listener=socket.socket();listener.bind(('127.0.0.1',0));listener.listen()
    port=listener.getsockname()[1]; events=[]; first=threading.Event(); recovered=threading.Event(); answered=threading.Event(); failures=[]
    def exact(s,n):
        b=b''
        while len(b)<n:
            c=s.recv(n-len(b))
            if not c: raise EOFError()
            b+=c
        return b
    def frame(s,opcode,payload):
        h=bytes([128|opcode]);n=len(payload)
        h+=bytes([n]) if n<126 else bytes([126])+struct.pack('!H',n)
        s.sendall(h+payload)
    def send(s,v):frame(s,1,json.dumps(v).encode())
    def receive(s):
        a,b=exact(s,2); n=b&127
        if n==126:n=struct.unpack('!H',exact(s,2))[0]
        if n==127:n=struct.unpack('!Q',exact(s,8))[0]
        mask=exact(s,4) if b&128 else None;data=exact(s,n)
        if mask:data=bytes(c^mask[i%4] for i,c in enumerate(data))
        return a&15,data
    messages=[{'role':'assistant','content':'**Veyterm** is ready. This is a local test session.'}]
    media=threading.Event(); older=threading.Event()
    voice=threading.Event()
    sound=os.environ.get('VT_AUDIO')
    audio=pathlib.Path(sound).read_bytes() if sound else b''
    movie=os.environ.get("VT_MOVIE")
    def photo():
        try:
            raw,_=listener.accept()
            with context.wrap_socket(raw,server_side=True) as conn:
                headers=b''
                while not headers.endswith(b'\r\n\r\n'):headers+=exact(conn,1)
                path=headers.split()[1]
                assert path in {b'/api/chat/media/outgoing/sample/full', b'/api/chat/media/outgoing/old/full'}
                assert b'authorization: bearer fixture' in headers.lower()
                video=movie and path.endswith(b'/old/full')
                mime=b'video/mp4' if video else b'image/png'
                image=pathlib.Path(movie if video else 'ios/icon.png').read_bytes()
                conn.sendall(b'HTTP/1.1 200 OK\r\nContent-Type: '+mime+b'\r\nContent-Length: '+str(len(image)).encode()+b'\r\nConnection: close\r\n\r\n'+image)
                if path.endswith(b'/old/full'): older.set()
                else: media.set()
        except Exception as e: failures.append(str(e))
    messages=[{'role':'assistant','content':'History '+str(i)} for i in range(60)]+messages
    messages[-1]['content']=[{'type':'text','text':'**Veyterm** is ready.'},{'type':'image','url':'/api/chat/media/outgoing/sample/full','fileName':'Sample.png'}]
    messages[1]['content']=[{'type':'video' if movie else 'image','url':'/api/chat/media/outgoing/old/full','fileName':'Earlier.mp4' if movie else 'Earlier.png'}]
    messages[2]['content']=[{'type':'file','url':'/api/chat/media/outgoing/pdf/full','fileName':'Skip.pdf'}]
    def serve():
        try:
            for connection in [2]:
                raw,_=listener.accept();s=context.wrap_socket(raw,server_side=True);s.settimeout(120)
                headers=b''
                while not headers.endswith(b'\r\n\r\n'):headers+=exact(s,1)
                for _ in range(2): threading.Thread(target=photo,daemon=True).start()
                key=next(line.split(b':',1)[1].strip() for line in headers.split(b'\r\n') if line.lower().startswith(b'sec-websocket-key:'))
                accept=base64.b64encode(hashlib.sha1(key+b'258EAFA5-E914-47DA-95CA-C5AB0DC85B11').digest())
                s.sendall(b'HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: '+accept+b'\r\n\r\n')
                send(s,{'type':'event','event':'connect.challenge','payload':{'nonce':'local-fault-test','ts':int(time.time()*1000)}})
                try:
                    while True:
                        op,data=receive(s)
                        if op==8:break
                        if op==9:
                            events.append((connection,'ping'))
                            if connection==2:frame(s,10,data)
                            continue
                        if op!=1:continue
                        r=json.loads(data);method=r['method'];params=r.get('params',{});events.append((connection,method))
                        if method=='connect':result={'server':{'version':'test'},'features':{'methods':['sessions.list']}}
                        elif method=='sessions.list':result={'sessions':[{'key':'veyterm-fault-test','displayName':'Link test','model':'local'}]}
                        elif method=='chat.history':
                            result={'messages':list(messages)}
                            (first if connection==1 else recovered).set()
                        elif method=='commands.list':result={'commands':[]}
                        elif method=='models.list':result={'models':[]}
                        elif method=='chat.send':
                            if params.get('attachments'):
                                assert not voice.is_set(), 'unexpected second voice message'
                                item,=params['attachments']
                                assert item['mimeType']=='audio/mp4' and item['fileName'].endswith('.m4a')
                                assert base64.b64decode(item['content'])==audio
                                voice.set()
                            messages.append({'role':'user','content':params['message']})
                            events.append((connection,'message:'+params['message']))
                            if connection==1:continue # accept, but deliberately lose acknowledgment
                            result={'runId':params['idempotencyKey'],'status':'started'}
                        else:result={}
                        send(s,{'type':'res','id':r['id'],'ok':True,'payload':result})
                        if method=='chat.send':
                            messages.append({'role':'assistant','content':'Connected over **WSS**.\n\n```sh\necho Veyterm\n```'})
                            send(s,{'type':'event','event':'chat','payload':{'sessionKey':'veyterm-fault-test','runId':params['idempotencyKey'],'state':'final','message':messages[-1]}})
                            answered.set()
                except EOFError:pass
                finally:s.close()
        except Exception as e:failures.append(type(e).__name__+': '+str(e))
    threading.Thread(target=serve,daemon=True).start()

    device=os.environ['VT_SIM']
    if '--ui' in __import__('sys').argv:
        import plistlib
        root=pathlib.Path('target/Xcode-iphonesimulator')
        plan=next(root.glob('Build/Products/Veyterm_*.xctestrun'))
        cfg=plistlib.loads(plan.read_bytes())
        for test in (cfg['TestConfigurations'][0]['TestTargets'] if 'TestConfigurations' in cfg else [v for k,v in cfg.items() if not k.startswith('__')]):
            test.setdefault('EnvironmentVariables',{}).update(VT_TEST_PORT=str(port),VT_TEST_PIN=pin)
            if 'VT_EXPECT_VERBOSE' in os.environ:
                test['EnvironmentVariables']['VT_TEST_VERBOSE']=os.environ['VT_EXPECT_VERBOSE']
            if sound: test['EnvironmentVariables']['VT_TEST_AUDIO']=base64.b64encode(audio).decode()
        copy=plan.with_name('chat.xctestrun')
        copy.write_bytes(plistlib.dumps(cfg))
        subprocess.run(['xcodebuild','test-without-building','-xctestrun',str(copy),'-destination','id='+device,'-parallel-testing-enabled','NO'],check=True)
        assert media.is_set() and older.is_set() and answered.is_set() and not failures, failures
        if sound: assert voice.is_set()
        raise SystemExit
    subprocess.run(['xcrun','simctl','launch' ,'--terminate-running-process',device,'org.example.veyterm'],env={**os.environ,'SIMCTL_CHILD_VT_TEST_PIN':pin,'SIMCTL_CHILD_VT_TEST_PORT':str(port)},check=True)
    answered.wait(14)
    print(events, failures,flush=True)
    time.sleep(2)
    subprocess.run(['xcrun','simctl','io',device,'screenshot','chat.png'],check=True)
    assert answered.is_set() and messages[-2]['content']=='Check the link' and media.is_set() and not failures
