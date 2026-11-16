# Infraestructura como Código (IaC) — La Generación Dorada

Repositorio de **Infraestructura como Código (IaC)** basado en **AWS CloudFormation** y **PowerShell** para el despliegue automatizado del *Sistema de Información Web para la Gestión Integral de un Colegio de Educación Secundaria — La Generación Dorada*.

---

## 1. Estructura del Repositorio

```text
infra_project/
├── README.md                       # Documentación y guía de despliegue
├── .gitignore                      # Reglas de exclusión de Git (.env, *.log, etc.)
├── deploy.ps1                      # Orquestador maestro idempotente con protección de Change Sets
├── templates/                      # Plantillas declarativas de AWS CloudFormation
│   ├── network.yaml                # 1. VPC (10.0.0.0/16), 2 Subredes Públicas, 2 Privadas e IGW
│   ├── security-nat.yaml           # 2. EIP, NAT Gateway, Ruta Privada y Security Groups (ALB, EC2, RDS)
│   ├── storage.yaml                # 3. Bucket S3 privado, cifrado (AES256) y versionado para Bootstrap
│   ├── database.yaml               # 4. DB Subnet Group e instancia Amazon RDS for PostgreSQL (Single-AZ)
│   ├── loadbalancer.yaml           # 5. Certificado ACM, Target Group, ALB y Listeners HTTP (301) / HTTPS (443)
│   ├── compute.yaml                # 6. Instancia EC2 Windows Server 2022 (50 GB gp3, LabInstanceProfile y UserData)
│   └── observability.yaml          # 7. Dashboard CloudWatch (ALB, EC2, RDS, NAT) y 3 Alarmas Proactivas
├── scripts/
│   └── setup-server.ps1            # Script de aprovisionamiento interno de Windows Server (Node 24, Git, Apache 2.4, NSSM y .env)
└── docs/
    └── .gitkeep                    # Documentación y diagramas de arquitectura física
```

---

## 2. Requisitos Previos

1. **AWS CLI v2** instalado y autenticado con las credenciales activas de **AWS Academy Learner Lab** (`~/.aws/credentials`) en la región `us-east-1`.
2. **Par de claves EC2 (Key Pair)**: debe existir en `us-east-1` con el nombre `llave-generacion-dorada`.
3. **Binario de Apache Lounge (Win64 VS17)**:
   - Descarga `httpd-2.4.66-251206-Win64-VS17.zip` en tu carpeta de Descargas (`$env:USERPROFILE\Downloads\httpd-2.4.66-251206-Win64-VS17.zip`), o indícale la ruta con `-ApacheZipPath`.
   - *Nota:* El orquestador verifica con `aws s3api head-object` si el ZIP ya existe en el bucket S3 (`s3://infra-generacion-dorada-<AccountId>/artifacts/httpd-2.4.66-251206-Win64-VS17.zip`) y solo lo sube la primera vez.
4. **Secreto en AWS Secrets Manager** *(opcional antes del primer arranque)*:
   - Secreto `produccion/generacion-dorada-env` en `us-east-1` con las variables del backend.

---

## 3. Orden de Despliegue y Stacks

El script `deploy.ps1` gestiona los 7 stacks en orden estricto de dependencias:

| Orden | Clave (`-Stacks`) | Nombre del Stack en AWS | Plantilla |
| :---: | :--- | :--- | :--- |
| **1** | `network` | `red-generacion-dorada` | `templates/network.yaml` |
| **2** | `security-nat` | `seguridad-nat-generacion-dorada` | `templates/security-nat.yaml` |
| **3** | `storage` | `storage-generacion-dorada` | `templates/storage.yaml` *(+ subida a S3)* |
| **4** | `database` | `base-datos-generacion-dorada` | `templates/database.yaml` |
| **5** | `loadbalancer` | `balanceador-generacion-dorada` | `templates/loadbalancer.yaml` |
| **6** | `compute` | `computo-generacion-dorada` | `templates/compute.yaml` *(+ registro en ALB)* |
| **7** | `observability` | `observabilidad-generacion-dorada` | `templates/observability.yaml` |

---

## 4. Protección contra Reemplazos Accidentales

Para cualquier stack que **ya exista** en AWS:
1. `deploy.ps1` genera primero un **Change Set sin ejecutarlo** (`--no-execute-changeset`).
2. Inspecciona los cambios con `aws cloudformation describe-change-set` e imprime una tabla con `Recurso`, `Tipo`, `Accion` y `Replacement`.
3. Si algún recurso tiene `Replacement = True`, `Replacement = Conditional` o `Accion = Remove`, el script **se detiene automáticamente** para proteger la infraestructura, salvo que pases explícitamente el switch `-AllowReplacement`.

---

## 5. Ejemplos de Uso

Ejecuta los comandos desde PowerShell (puedes invocarlo desde `infra_project/` o desde cualquier ruta):

### Despliegue completo (todos los stacks en orden)
```powershell
.\deploy.ps1
```

### Modo simulación (`-DryRun`: crea e inspecciona los Change Sets sin aplicarlos)
```powershell
.\deploy.ps1 -DryRun
```

### Desplegar únicamente stacks específicos (`-Stacks`)
Puedes pasar las claves cortas (`network`, `security-nat`, `storage`, `database`, `loadbalancer`, `compute`, `observability`) o los nombres completos de los stacks:
```powershell
# Desplegar solo el Dashboard y Alarmas de Observabilidad
.\deploy.ps1 -Stacks observability

# Actualizar solo Base de Datos y Observabilidad
.\deploy.ps1 -Stacks database, observability
```

### Autorizar un cambio que requiere reemplazo de recursos (`-AllowReplacement`)
```powershell
.\deploy.ps1 -Stacks compute -AllowReplacement
```
