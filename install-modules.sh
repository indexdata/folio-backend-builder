# Installs the configured modules for each tenant.
# The first user of each tenant bootstraps its permissions.
here=${0%/*}
projectFile=$1
if [[ -z "$projectFile" ]]; then
  printf "Please provide JSON config file listing and configuring modules to be install:  ./install-modules.sh projects/my-folio.json\n"
  exit
fi
if [[ ! -f "$projectFile" ]]; then
  printf "\n\nError: Could not find JSON config file [%s]. Got to bail.\n\n" "$projectFile"
  exit 
fi
started=$(date)

# Import jq functions for retrieving installation instructions from the passed-in configuration file
source "$here/lib/ConfigReader.sh"
source "$here/lib/Utils.sh"

# Validate all tenant configurations before making any Okapi requests.
if ! configuredTenants=$(tenantConfigs "$projectFile"); then
  printf 'Expected a nonempty tenants array in %s.\n' "$projectFile" >&2
  exit 1
fi
declare -A tenantIds
tenantIndex=0
while IFS= read -r tenantConfig; do
  if ! tenantId=$(jq -er '
    def nonempty_string: type == "string" and length > 0;
    .users[0] as $admin
    | select(
        (.tenant.id | nonempty_string and (test("[\\r\\n]") | not)) and
        ($admin.user.id | nonempty_string) and
        ($admin.user.username | nonempty_string) and
        ($admin.credentials.password | nonempty_string) and
        ($admin.credentials.userId == $admin.user.id)
      )
    | .tenant.id
  ' <<< "$tenantConfig"); then
    printf 'Expected a tenant ID, bootstrap username and password, and matching user and credentials IDs in tenants[%s] of %s.\n' "$tenantIndex" "$projectFile" >&2
    exit 1
  fi
  if [[ -n "${tenantIds[$tenantId]}" ]]; then
    printf 'Duplicate tenant ID %s in %s.\n' "$tenantId" "$projectFile" >&2
    exit 1
  fi
  tenantIds[$tenantId]=1
  ((tenantIndex += 1))
done <<< "$configuredTenants"

# Functions for: Error reporting, manipulation of descriptors, registration and deployment.

## Error reporting functions
Errors=()
format="\nSTATUS::%{response_code}\nURL::%{url}"
function statusCode() {
  formattedResponse="$1"
  printf "%s\n " "$formattedResponse" | sed -n -e 's/STATUS:://p'
}
function logError() {
  Errors=("${Errors[@]}" "$1")
}
function report() {
  resp="$1"
  status=$(statusCode "$resp")
  if [[ "$status" == "200" || "$status" == "201" ]]; then
    printf "\n";
  else
    logError "$resp"
    printf "%s\n" "$resp"
    return 1
  fi
}
## For docker based deployment, PG_HOST is changed from the common 'postgres' to the IP of this host
## It's not known if the method for obtaining the host IP below is cross-platform.
function setPgHostInModuleDescriptor() {
  moduleName=$1
  thisHost=$(hostname -I | { read first rest ; echo $first ; })
  sourceDirectory=$(moduleDirectory "$moduleName" "$projectFile")
  newMd=$(jq --arg pgHost "$thisHost" -r '(.launchDescriptor.env[] | select(.name == "DB_HOST")).value=$pgHost ' "$sourceDirectory/$moduleName/target/ModuleDescriptor.json")
  echo "$newMd" > "$sourceDirectory/$moduleName/target/ModuleDescriptor.json"
}
## Register and deploy each module once for this Okapi instance.
declare -A deployedModules
function registerAndDeploy() {
  if [[ -n "${deployedModules[$1]}" ]]; then
    [[ "${deployedModules[$1]}" == "deployed" ]]
    return
  fi
  deployedModules[$1]=failed
  moduleName=$1
  if [[ -z $(moduleConfig "$moduleName" "$projectFile") ]]; then
    logError "No configuration found in $projectFile for $moduleName."
    return 1
  fi
  sourceDirectory=$(moduleDirectory "$moduleName" "$projectFile")
  method=$(deploymentMethod "$moduleName" "$projectFile")
  moduleId=$(moduleDescriptorId "$moduleName" "$projectFile")
  if [[ -n "$moduleId" ]]; then
    if [[ "$method" == "DOCKER" ]]; then
        setPgHostInModuleDescriptor "$moduleName"
    fi
    printf "Register %-40s" "$moduleId"
    report "$(curl -s -w "$format" -H "Content-type: application/json" -d @"$sourceDirectory"/"$moduleName"/target/ModuleDescriptor.json http://localhost:9130/_/proxy/modules)" || return 1
    jarFile=$(pathToJar "$moduleName" "$projectFile")
    if [[ $jarFile == "null" ]]; then
      filesAge="?"
    else
      fullPathToJar="$sourceDirectory"/"$moduleName"/"$jarFile"
      if [[ -f "$fullPathToJar" ]]; then
        filesAge="$(filesAge "$fullPathToJar")"
      else
        altName="${fullPathToJar%/*}/$moduleId.jar"
        if [[ -f "$altName" ]]; then
          printf "Project file says %s but got %s\n" "${fullPathToJar##*/}" "${altName##*/}"
          filesAge="$(filesAge "$altName")"
        else
          logError "Could not find jar file. $moduleName not being installed. "
        fi
      fi
    fi
    printf "Deploy   - %-40s%s from %s %s  Age: %s" "$moduleId" "$(gitStatus "$sourceDirectory/$moduleName")" "$sourceDirectory" "$(moduleRepo "$moduleName" "$projectFile")" "$filesAge"
    if [[ "$method" == "DD" ]]
      then
        deploymentDescriptor=$(makeDeploymentDescriptor "$moduleName" "$projectFile")
        report "$(curl -s -w "$format" -H "Content-type: application/json" -d "$deploymentDescriptor" http://localhost:9130/_/discovery/modules)" || return 1
    else
        report "$(curl -s -w "$format" -H "Content-type: application/json" -d '{"srvcId": "'"$moduleId"'", "nodeId": "localhost"}' http://localhost:9130/_/discovery/modules)" || return 1
    fi
  else
    logError "Could not find module id. $moduleName not being installed. "
    return 1
  fi
  deployedModules[$1]=deployed
}

# Module deployment is shared, but the faker must be enabled for each tenant.
function deployFaker() {
  local pathToFaker="$here/lib/api-faker"
  local moduleDescriptor deploymentDescriptor
  if [ ! -f "$pathToFaker/target/mod-fake-fat.jar" ];  then
    mvn clean install -f "$pathToFaker" || return 1
  fi
  moduleDescriptor=$(jq --argjson provides "$provides" '.provides=$provides' "$pathToFaker/descriptors/ModuleDescriptor.json")
  printf "Declare fake APIs."
  report "$(curl -s -w "$format" -H "Content-type: application/json" -d "$moduleDescriptor" http://localhost:9130/_/proxy/modules)" || return 1
  deploymentDescriptor=$(jq --arg jarPath "$pathToFaker/target" -r '(.descriptor.exec)="java -Dport=%p -DlogLevel=INFO -jar "+$jarPath+"/mod-fake-fat.jar"' "$pathToFaker/descriptors/DeploymentDescriptor.json")
  printf "Deploy stub."
  report "$(curl -s -w "$format" -H "Content-type: application/json" -d "$deploymentDescriptor" http://localhost:9130/_/discovery/modules)"
}

basicModules=$(jq -r '.basicModules[] | .name' "$projectFile")
selectedModules=$(jq -r '.selectedModules[] | select(.name != null) | .name' "$projectFile")
provides=$(jq -r '.fakeApis.provides' "$projectFile")
fakerDeployment=pending

function installTenant() {
  local tenant tenantId tenantPathId tenantUrl tenantHeader
  local bootstrapUser bootstrapCredentials userId username initialPermissions PU_ID loginPayload TOKEN
  local name moduleId authId usersId tenantParams respAssign userPermissions permission
  tenant=$(jq -c '.tenant' <<< "$1")
  tenantId=$(jq -r '.id' <<< "$tenant")
  tenantPathId=$(jq -nr --arg id "$tenantId" '$id | @uri')
  tenantUrl="http://localhost:9130/_/proxy/tenants/$tenantPathId"
  tenantHeader="X-Okapi-Tenant: $tenantId"
  bootstrapUser=$(jq -c '.users[0].user' <<< "$1")
  bootstrapCredentials=$(jq -c '.users[0].credentials' <<< "$1")
  userId=$(jq -r '.id' <<< "$bootstrapUser")
  username=$(jq -r '.username' <<< "$bootstrapUser")

  printf "\nCreate tenant %s. " "$tenantId"
  report "$(curl -s -w "$format" -H "Content-type: application/json" -d "$tenant" http://localhost:9130/_/proxy/tenants)" || return 1
  if [[ "$provides" != "null" ]]; then
    if [[ "$fakerDeployment" == "pending" ]]; then
      fakerDeployment=failed
      deployFaker || return 1
      fakerDeployment=deployed
    fi
    [[ "$fakerDeployment" == "deployed" ]] || return 1
    printf "Enable faker for %s. " "$tenantId"
    report "$(curl -s -w "$format" -H "Content-type: application/json" -d '{"id": "mod-fake-1.0.0"}' "$tenantUrl/modules")" || return 1
  fi

  ### Install basic modules
  for name in $basicModules; do
    registerAndDeploy "$name" || return 1
    if [[ "$name" != "mod-authtoken" && "$name" != "mod-users-bl" ]]; then  # Activation deferred until permissions are bootstrapped.
      moduleId=$(moduleDescriptorId "$name" "$projectFile")
      printf "Install  - %-40s" "$moduleId"
      report "$(curl -s -w "$format" -H "Content-type: application/json" -d '{"id": "'"$moduleId"'"}' "$tenantUrl/modules")" || return 1
    fi
  done
  ### Create a user with credentials and initial permissions
  printf "***********************\n"
  printf "Create user %s. " "$username"
  report "$(curl -s -w "$format" -H "$tenantHeader" -H "Content-type: application/json" -d "$bootstrapUser" http://localhost:9130/users)" || return 1
  printf "Give %s credentials. " "$username"
  report "$(curl -s -w "$format" -H "$tenantHeader" -H "Content-type: application/json" -d "$bootstrapCredentials" http://localhost:9130/authn/credentials)" || return 1
  printf "Give %s initial permissions.\n" "$username"
  initialPermissions=$(jq -n --arg userId "$userId" '{
    userId: $userId,
    permissions: ["perms.all", "login.all", "users.all", "configuration.all", "perms.users.item.post"]
  }')
  PU_ID=$(curl -s -H "$tenantHeader" -H "Content-type: application/json" -d "$initialPermissions" http://localhost:9130/perms/users | jq -r '.id')
  if [[ -z "$PU_ID" || "$PU_ID" == "null" ]]; then
    printf "Error: There was a problem giving %s initial permissions.\n" "$username"
    logError "There was a problem giving $username initial permissions."
    return 1
  fi
  printf "***********************\n"
  authId=$(moduleDescriptorId "mod-authtoken" "$projectFile")
  printf "Assign mod-authtoken to %s. " "$tenantId"
  report "$(curl -s -w "$format" -H "Content-type: application/json" -d '{"id": "'"$authId"'"}' "$tenantUrl/modules")" || return 1
  usersId=$(moduleDescriptorId "mod-users-bl" "$projectFile" )
  printf "Assign mod-users-bl to %s. " "$tenantId"
  report "$(curl -s -w "$format" -H "Content-type: application/json" -d '{"id": "'"$usersId"'"}' "$tenantUrl/modules")" || return 1
  printf "***********************\n"

  loginPayload=$(jq --arg username "$username" '{username: $username, password}' <<< "$bootstrapCredentials")
  TOKEN=$(curl -s -X POST -D - -H "Content-type: application/json" -H "$tenantHeader" -d "$loginPayload" "http://localhost:9130/authn/login" | grep -i '^x-okapi-token:' | tr -d '\r' | cut -d " " -f2)

  if [[ -z "$TOKEN" ]]; then
    logError "Could not log in as $username for tenant $tenantId."
    return 1
  fi

  ## Install selected (=optional) modules
  for name in $selectedModules; do
    registerAndDeploy "$name" || continue
    moduleId=$(moduleDescriptorId "$name" "$projectFile" )
    tenantParams=$(installParameters "$name" "$projectFile")
    if [[ -n "$tenantParams" ]]; then
      # Has tenant init parameters - send to 'install' end-point
      printf "Install  - %s with parameters %s (%s)" "$name" "$tenantParams" "$(javaMem "$name" "$projectFile")"
      respAssign="$(curl -s -w "$format" -H "Content-type: application/json" -d '[{"id": "'"$moduleId"'", "action": "enable"}]' "$tenantUrl/install?tenantParameters=$tenantParams")"
    else
      printf "Assign   - %-40s (%s)" "$name" "$(javaMem "$name" "$projectFile")"
      respAssign="$(curl -s -w "$format" -H "Content-type: application/json" -d '{"id": "'"$moduleId"'", "action": "enable"}' "$tenantUrl/modules")"
    fi
    if report "$respAssign"; then
      userPermissions=$(permissions "$name" "$projectFile")
      for permission in $userPermissions; do
        printf " - Permit %s. " "$permission"
        report "$(curl -s -w "$format" -H "X-Okapi-Token: $TOKEN" -H "$tenantHeader" -H "Content-type: application/json" \
          -d '{"permissionName": "'"$permission"'"}' http://localhost:9130/perms/users/"$PU_ID"/permissions)"
      done
    else
      printf "Installation of %s failed, cannot assign permissions.\n" "$name"
    fi
  done

  printf "\nInstalled modules for %s\n" "$tenantId"
  curl -s "$tenantUrl/modules" | jq -r '.[].id'
}

while IFS= read -r tenantConfig; do
  if ! installTenant "$tenantConfig" </dev/null; then
    logError "Installation stopped for tenant $(jq -r '.tenant.id' <<< "$tenantConfig")."
  fi
done <<< "$configuredTenants"

printf "\n\nInstallation of a FOLIO using %s finished\n\n" "$projectFile"
## Report any errors
if [ "${#Errors[@]}" == "0" ]; then
  printf "\n\nThe installation of [%s] completed!\n\n" "$projectFile"
  printf "Started: %s\n" "$started"
  printf "Ended:   %s\n" "$(date)"
else
  printf "\n\n************************************************\nThe installation had errors:\n\n"
  for i in "${Errors[@]}"; do
    printf "  * %s\n" "$i"
  done
  printf "\nThe installation had errors\n************************************************\n\n"
  exit 1
fi
