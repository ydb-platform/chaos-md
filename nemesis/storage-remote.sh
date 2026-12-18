#!/usr/bin/env bash
set -euo pipefail
umask 077
action=$1 operation=$2 bin=$3 profile=$4 endpoint=$5 database=$6 ca=$7 port=$8 recovery=$9
shift 9
[[ $operation =~ ^[0-9a-f]{32}$ ]]
fail() { echo "YDB: $*" >&2; exit 1; }

# Сравниваем с полным составом группы, а не только с ответившими узлами.
groups_ready() {
    local required=$1
    {
        ydb_api '/viewer/bsgroupinfo?enums=true' || return 1
        printf '\n'
        ydb_api '/viewer/vdiskinfo?enums=true' || return 1
    } | jq -se --argjson ids "$required" '
        def key: [.GroupID,.GroupGeneration,.Ring,.Domain,.VDisk]
            | if all(.[]; type=="number") then join(":") else error("VDiskId") end;
        if length!=2 or ($ids|length)==0 then error("нет данных о группах") else . end
        | INDEX(.[0].BSGroupStateInfo[]; .GroupID|tostring) as $groups
        | INDEX(.[1].VDiskStateInfo[] | select(.DonorMode != true); .VDiskId|key) as $actual
        | all($ids[]; . as $id | $groups[$id|tostring] as $g
            | ($g.VDiskIds|length)>0 and ($g.VDiskNodeIds|length)==($g.VDiskIds|length)
            and ($g.VDiskIds|map(key)|unique|length)==($g.VDiskIds|length)
            and all($g.VDiskIds|keys[]; . as $i
                | $actual[$g.VDiskIds[$i]|key] as $d
                | $d.VDiskId.GroupID==$id and $d.VDiskId.GroupGeneration==$g.GroupGeneration
                  and $d.NodeId>0 and $d.NodeId==$g.VDiskNodeIds[$i]
                  and $d.VDiskState=="OK" and $d.Replicated==true))' >/dev/null
}

local_groups() {
    ydb_api '/viewer/vdiskinfo?node_id=0&enums=true' | jq -cer '
        [.VDiskStateInfo[] | select(.DonorMode!=true)] as $v
        | if ($v|length)>0 and all($v[]; .VDiskState=="OK" and .Replicated==true
            and (.VDiskId.GroupID|type)=="number")
          and ([$v[].NodeId]|unique|length)==1 and ($v[0].NodeId>0)
          then "\($v[0].NodeId):\([$v[].VDiskId.GroupID]|unique|tojson)"
          else error("нет готовых VDisk на узле") end'
}

storage_ready() {
    local current required=$1
    current=$(local_groups) || return 1
    [[ -z $required || "$current" == "$required" ]] || return 1
    groups_ready "${current#*:}" || return 1
    echo "$current"
}

if [[ $action == health-* ]]; then
    service=$1 required=$2
    url="https://$(hostname -f):$port"
    deadline=$((SECONDS + recovery))
    while :; do
        if systemctl is-active --quiet "$service" && (ydb_get_token && storage_ready "$required"); then exit 0; fi
        [[ $action == health-wait && $SECONDS -lt $deadline ]] || fail 'Группы не подтвердили полную репликацию'
        sleep 5
    done
fi
